# ADR 0010: Incoming Request Timeouts

- **Status**: Accepted (2026-12-06; addresses `docs/security.md` T4 and T5, issue [#156](https://github.com/eelcoh/punk/issues/156); builds on [ADR 0009](0009-request-isolation.md))
- **Context**: Robust JSON API priority (roadmap, punk#19), security model T4 (availability) and T5 (resource bounds)

## Context

A punk server runs a fixed pool of ambit worker threads (`ambit-server-std`,
shared by both the Linux native host and the Hermit unikernel). When all workers
are busy and the accept queue fills, ambit answers `503 Service Unavailable` to
every new client. Today a single slow request can hold a worker far longer than
intended—or indefinitely:

1. `punk.toml` accepts `[limits] request-timeout = "5s"` and `punk check
   --schema` records it in `capabilities.json` (`Limits::request_timeout`). The
   server host (`platforms/server/host`) parses it, but **never enforces it on
   incoming requests**.
2. `platforms/server/http` uses `request-timeout` only to cap a single outbound
   HTTP call to `min(10s, max(1ms, request_timeout / 2))`. Multiple sequential
   outbound calls can still exceed `request-timeout`.
3. `platforms/server/postgres` sets a fixed 30 s `statement_timeout` per
   connection (`DEFAULT_STATEMENT_TIMEOUT`) and a 5 s pool wait, independent
   of `request-timeout`. A handler making several slow queries—or one query when
   `request-timeout` is 2 s—is not bounded by `request-timeout`.
4. `platforms/server/mongo` sets 5 s connect and server-selection timeouts, but
   **no operation timeout at all**. A slow query, aggregation, or lock wait in
   Mongo can hold a worker indefinitely.
5. Pure Roc computation inside a handler has no time check at all.

Meanwhile, **slow clients** (reading headers/body and writing the response) are
already bounded by ambit's blocking HTTP/1.1 server
(`ambit/platforms/server/std/src/serve.rs`):

- `IO_TIMEOUT = 10s` for every socket read and write;
- `DEADLINE = 30s` overall to read the request line, headers (`MAX_HEAD = 16
  KiB`, `MAX_HEADERS = 64`), and body (`MAX_BODY = 1 MiB`), answering `408
  Request Timeout` if exceeded;
- one request per connection (no keep-alive), a 1 s post-response drain, and
  immediate `503` when the accept queue is full.

Constraints:

- Must work in a Linux container **and** in the Hermit unikernel (no processes,
  no POSIX signals, no `timer_create`, single address space).
- Must not change ambit's API (`Handler::handle(&self, req: Request) ->
  Response` receives a complete `Request` and returns a complete `Response`).
- Must keep the [ADR 0009](0009-request-isolation.md) invariants: no leaks of
  Roc memory, open Postgres/Mongo transactions are rolled back when a request
  ends early, and hosted functions are never jumped out of while holding Rust
  locks or drop guards.
- Deterministic simulations (`Sim` under `platforms/server/host/src/sim.rs`)
  must remain deterministic on slow machines.
- Must remain meaningful after roadmap L replaces Roc with generated Rust.

## Options considered

### 1. How `request-timeout` applies to I/O waits

#### 1A. Static per-operation timeouts only

Keep fixed timeouts per backend (e.g. Postgres `statement_timeout`, Mongo
`max_time`, outbound HTTP timeout) derived statically from `request-timeout` at
startup.

- *Pros*: Small change; no per-request deadline state.
- *Cons*: Does not enforce a whole-request budget. A handler that runs five
  queries or three outbound HTTP calls can take 5x the configured
  `request-timeout`. Setting each operation to `request_timeout / N` is
  arbitrary and hurts legitimate single-query handlers.

#### 1B. One monotonic request deadline propagated as remaining budget (recommended)

When `App::handle` starts a request (outside deterministic `Sim` runs; see
section 6), it computes a single monotonic deadline
`Instant::now() + effective_timeout` and stores it in thread-local request
state (exposed by `punk-server` as `request_deadline() -> Option<Instant>` /
`remaining_timeout() -> Option<Duration>`, using `Instant::now()` rather than
`app.clock` so NTP jumps cannot cause spurious timeouts).

The deadline **stops work that has not completed yet**; it does **not** turn a
finished response into a `504`:

- **Before every hosted call** (Postgres, Mongo, outbound HTTP, KV, etc.): if
  the deadline has already elapsed, the host marks `Trap::Timeout` on the
  request boundary and refuses to start a new operation (including `commit!`).
- **Postgres (`punk-server-postgres`)**:
  - Pool acquisition (`Pool::take`) waits at most `min(pool.wait, remaining)`,
    and opening a new connection caps `connect_timeout` by `remaining` when
    smaller.
  - Statement execution caps Postgres's `statement_timeout` to
    `min(pool.statement_timeout, remaining)` (rounded up to at least 1 ms, never
    0, which disables Postgres's timeout) using **`SET LOCAL statement_timeout
    = <ms>` inside a transaction**—both inside `Db.transaction!` / `Db.runAs!`
    and by wrapping standalone queries in a short transaction whenever the
    remaining budget is tighter than the connection's session
    `statement_timeout`. Because `SET LOCAL` is strictly transaction-scoped,
    Postgres automatically restores the session default on commit or rollback,
    so a pooled connection can never retain a stale per-request timeout after
    an error or escape. (If `ROLLBACK` fails on drop, `PgTransaction::drop`
    already discards the connection instead of returning it to the pool.)
  - The host issues `SET LOCAL statement_timeout` directly on the connection,
    never as app SQL (`Sql.query`), so it cannot weaken or collide with rule
    `P303` (`src/punk/rawsql.zig`, #75), which still refuses `SET`, `RESET`,
    `set_config`, `DO`, etc. in all app SQL.
  - If Postgres cancels a query with SQLSTATE `57014` after the deadline has
    elapsed, the host marks `Trap::Timeout` so the request ends with `504`
    instead of letting the handler mask the cutoff as a `500` or `200`, and
    `with_app`'s `Reset` drop guard rolls back any open `PgTransaction`.
- **Mongo (`punk-server-mongo`)**:
  - Mongo's server-side `maxTimeMS` (`max_time`) is weaker than Postgres's
    timeout model: it bounds server-side query/aggregation execution, but does
    **not** bound driver pool checkout, server selection, network stalls, or
    `commit_transaction` / `abort_transaction` round trips, and `mongodb` 3.x
    does not provide full client-side operation timeout (CSOT) across its sync
    wrappers.
  - `punk-server-mongo` therefore applies **both** layers:
    1. Set `max_time(remaining)` (rounded up to at least 1 ms) on operations
       that accept it so MongoDB cancels slow server-side work promptly.
    2. Bound every driver call client-side with `tokio::time::timeout(remaining,
       ...)` by driving `mongodb`'s async `Client` on an internal Tokio runtime
       (which `mongodb` already pulls in). This bounds pool checkout, server
       selection, command execution, cursor iteration, network stalls, and
       `commit_transaction`.
  - When either layer cuts off an operation at the deadline, the host marks
    `Trap::Timeout`. `with_app` rolls back any open `MongoTransaction` with its
    own short bounded client-side timeout (e.g. `tokio::time::timeout(2s,
    session.abort_transaction())`) so aborting an expired transaction cannot
    hang a worker either.
- **Outbound HTTP (`punk-server-http`)**:
  - Keeps `Client::from_capabilities_json`'s per-call cap
    (`min(DEFAULT_TIMEOUT, max(1ms, request_timeout / 2))`), and in `send`
    further caps the call's deadline by `min(self.timeout, remaining)` so
    multiple outbound calls share the single incoming request budget. If a call
    times out after the request deadline has elapsed, the host marks
    `Trap::Timeout`.
- **When `roc_handle` returns normally vs. when work was cut off**:
  - Inside a hosted function, the ADR 0009 `Hosted` guard prevents escaping
    across Rust frames. If a hosted call **was cut off** by the deadline
    (refused before starting because `remaining == 0`, or timed out/cancelled
    by Postgres, Mongo, or HTTP at the deadline), the host marks
    `Trap::Timeout`. The request then escapes at the next Roc allocation or
    hosted call—or, if the handler returns immediately (for instance returning
    a static literal on `Err _`), `guarded` sees `Trap::Timeout` and answers
    `504`, rolling back any open transactions and freeing Roc memory.
  - Conversely, if **no operation was cut off** and `roc_handle` finishes and
    returns a `RocResponse` after the deadline (for example, a standalone write
    just committed and the handler produced `201 Created`, or a non-allocating
    loop completed), the host **delivers that response** to the client and logs
    one sanitized `tracing::warn!` noting the slow request. Turning a completed
    response into a `504` would hide a write that already happened and invite
    unsafe retries.

- *Pros*: Enforces one true end-to-end deadline across any mix of Postgres,
  Mongo, and outbound HTTP calls without discarding completed responses. No
  change to ambit or existing `Database` / `Documents` / `HttpClient` trait
  signatures (the thread-local helper lives in `punk-server`, which all backend
  crates already depend on). Works identically on Linux and Hermit.
- *Cons*: In Postgres, `statement_timeout` is enforced by the Postgres server;
  if the TCP link to Postgres stalls silently mid-query (blackholed packets
  rather than a slow query), the client socket wait is bounded by TCP/driver
  timeouts rather than `statement_timeout` alone. (A follow-up can add socket
  read timeouts or cancellation tokens if needed.)

### 2. CPU-bound Roc code

#### 2A. I/O and hosted calls only

Check the deadline only when entering/leaving hosted functions.

- *Pros*: Simplest; zero overhead in `roc_alloc`.
- *Cons*: A pure Roc handler that loops over input-sized lists/strings/JSON
  (allocating and freeing repeatedly while staying below `request-memory`) runs
  to completion before returning, holding its worker past `request-timeout`.

#### 2B. Preemptive interruption via a timer signal (Linux only)

Arm a per-request POSIX timer (`timer_create` / `SIGALRM` or a watchdog thread
sending `pthread_kill`) and call `punk_escape` from the signal handler when
`HOSTED == 0`.

- *Pros*: Can interrupt even a non-allocating tight integer loop on Linux.
- *Cons*: **Does not work on Hermit** (no POSIX signals or asynchronous thread
  interruption). On Linux, jumping out of an asynchronous signal handler is
  fragile: the worker thread may be interrupted inside `malloc`/`free` (holding
  the allocator lock), inside `punk_roc_abi::allocate` while mutating the
  doubly-linked allocation ring, or inside compiler builtins. Making every
  region async-signal-safe adds significant unsafe complexity to the TCB for a
  Linux-only mechanism.

#### 2C. Cooperative checks at hosted calls and Roc allocations (recommended)

Extend ADR 0009's `punk_roc_abi::request` boundary with an optional
`deadline: Option<Instant>` and `Trap::Timeout(Duration)`:

- Check the deadline before hosted calls and periodically inside
  `punk_roc_abi::allocate` / `reallocate` (e.g. every 1024 allocations, so the
  fast path is one thread-local counter decrement with negligible overhead and
  no background watchdog thread).
- When the deadline has passed and `HOSTED == 0`, escape immediately through
  `punk_escape`, freeing all Roc allocations on the request ring and rolling
  back any open transactions—identical to `Trap::MemoryLimit`.
- When `HOSTED > 0`, never jump across Rust frames; only a cutoff at the
  deadline marks `Trap::Timeout`.

- *Pros*: Works identically on **Linux and Hermit** with zero signals, zero
  background threads, and zero async-signal-safety risk. Stops both I/O-bound
  handlers and allocating CPU-bound Roc handlers (list/string/JSON processing,
  non-tail recursion). Reuses the existing ADR 0009 boundary and ring cleanup.
- *Cons*: **Explicitly does not interrupt a pure non-allocating tail-recursive
  loop** (e.g. integer-only tail recursion that neither allocates on the heap
  nor calls any hosted function). Such a loop runs until it returns (at which
  point the response is delivered and logged as slow per 1B) or is stopped by a
  deployment/orchestrator watchdog.

Document this exact boundary clearly in `docs/security.md` (T4/T5) and
`platforms/server/README.md`. When roadmap L replaces Roc with generated Rust,
loop/tail-call cooperative checks can close the non-allocating loop gap on both
Linux and Hermit without OS signals.

### 3. Slow clients (slow headers, slow body upload, slow response read)

Because `ambit-server-std` reads the full HTTP request before invoking
`Handler::handle` and writes the full HTTP response after `Handler::handle`
returns, punk cannot shorten ambit's read/write timeouts without changing
ambit's API.

Ambit already bounds slow clients on both Linux and Hermit (`serve.rs`):

- 10 s per-read and per-write socket timeout;
- 30 s overall request-read deadline (`408 Request Timeout`);
- 16 KiB header limit (`431`), 1 MiB body limit (`413`), no keep-alive, and
  immediate `503` when the accept queue is full.

Decision for punk: keep slow-client framing at boundary ① (ambit), and define
`request-timeout` as the **handler execution deadline** (from entry into
`App::handle` to its return, covering boundaries ②–④). Document in
`docs/security.md` and `platforms/server/README.md` that deployments needing
client read/write timeouts tighter than ambit's 10 s / 30 s should set them at
a reverse proxy (or a future optional ambit `Listen` setting).

### 4. Status code and logging

- **Option 4A (`503 Service Unavailable`)**: Already used by ambit when the
  connection queue is full. Reusing `503` for handler timeouts makes it harder
  for clients, proxies, and operators to distinguish "server overloaded before
  running the request" from "this request's handler/database call timed out".
- **Option 4B (`504 Gateway Timeout`, recommended)**: Clearly separates a
  handler/downstream timeout (`504`) from queue saturation (`503`) and client
  read timeout (`408`). Response body is `request timed out\n` with
  `content-type: text/plain; charset=utf-8` (matching `internal error\n` for
  `500` and `payload too large\n` for `413`).
- **Logging**:
  - When a request is cut off (`504`): one `tracing::error!` line with
    sanitized `method` and `path`, configured `timeout_ms`, and `elapsed_ms`
    (e.g. `the request timed out (limit 5000 ms, elapsed 5004 ms)`).
  - When a request finishes normally past the deadline (response delivered):
    one `tracing::warn!` line with the same sanitized fields.
  - No request headers, body, secrets, or SQL parameters are logged.

### 5. Default when `request-timeout` is not set

- **Option 5A (no timeout by default)**: Safe behavior remains opt-in; apps
  without `[limits] request-timeout` (including Mongo-backed apps, which have
  no operation timeout today) can still hang workers forever.
- **Option 5B (`30s` default, recommended)**: When `limits.request_timeout` is
  `None`, `App::handle` defaults to **`30s`** (`DEFAULT_REQUEST_TIMEOUT`). This
  matches ambit's 30 s read deadline and `punk-server-postgres`'s 30 s
  `DEFAULT_STATEMENT_TIMEOUT`, makes availability protection default-on for
  Postgres, Mongo, outbound HTTP, and allocating Roc code alike, and still lets
  any app configure a tighter (e.g. `"5s"`) or longer (e.g. `"2m"`) limit in
  `punk.toml`.
- Zero durations (`"0ms"`, `"0s"`, `"0m"`) are rejected as invalid in both
  `punk.toml` checking (`src/punk/capabilities.zig`) and
  `Limits::from_capabilities_json`, so an app cannot accidentally disable or
  immediately trip the timeout.

### 6. Deterministic simulations (`Sim`)

With a real wall-clock `Instant::now()` deadline defaulting to `30s`, a slow CI
runner could spuriously time out a deterministic `Sim` test (`platforms/server/
host/src/sim.rs`).

`sim::World` constructs its `App` with the wall-clock deadline **disabled by
default** (opt-in only when a test explicitly configures a timeout), rather
than gating on `#[cfg(feature = "sim")]` globally—because server integration
tests compile `punk-server` with `--features sim` enabled while still testing
real `App::handle` timeout enforcement directly. This keeps `Sim` runs 100%
deterministic regardless of host CPU speed.

## Decision

Adopt **1B + 2C + 4B + 5B** with opt-in simulation deadlines (section 6):

1. Every incoming request handled by `punk-server`'s `App::handle` (outside
   `sim::World` unless explicitly enabled) runs under a single monotonic
   wall-clock deadline (`Instant::now() + timeout`), defaulting to **`30s`**
   when `[limits] request-timeout` is not set in `punk.toml` /
   `capabilities.json` (zero durations are rejected).
2. The remaining budget is propagated to **Postgres** (pool wait, connect
   timeout, and transaction-scoped `SET LOCAL statement_timeout`, issued
   directly by the host outside app SQL), **Mongo** (server-side `max_time`
   plus client-side `tokio::time::timeout` covering pool checkout, server
   selection, execution, cursor reads, commit, and bounded rollback abort), and
   **outbound HTTP** (capping each call's deadline by the remaining request
   budget).
3. The deadline stops work that has not completed yet via cooperative checks on
   **Linux and Hermit alike** using [ADR 0009](0009-request-isolation.md)'s
   request boundary (`Trap::Timeout`): checked before hosted calls, on I/O
   cutoff, and periodically during `roc_alloc` / `roc_realloc` (every 1024
   allocations). If the app already produced a response without being cut off,
   that response is delivered and logged as slow (`tracing::warn!`); otherwise
   the host answers **`504 Gateway Timeout`** (`request timed out\n`,
   `text/plain; charset=utf-8`), logs one sanitized `tracing::error!` line,
   rolls back open transactions, and frees all Roc memory. Pure non-allocating
   tail-recursive loops are explicitly documented as outside cooperative
   interruption until compiler safepoints exist.
4. Slow clients remain bounded by ambit's existing 10 s / 30 s socket timeouts
   (boundary ①) with no change to ambit's API.

**Platform contract**: *a `504` means the request was cut off, open
transactions were rolled back, its Roc memory was freed, and other workers were
unaffected—not that nothing was written earlier in the request.* A standalone
query outside a transaction that committed before the timeout stays committed;
use `Db.transaction!` (or `Mongo.transaction!`) to make multi-step writes
all-or-nothing on timeout. A response the app already produced before being cut
off is delivered and logged as slow. That contract carries over directly to the
roadmap L Rust compiler.

## Consequences

- **Behaviour change for existing apps (note in release notes)**: every server
  app without an explicit `[limits] request-timeout` in `punk.toml` now gets
  the `30s` incoming request deadline by default. Apps with legitimately longer
  endpoints must declare a larger `request-timeout` in `punk.toml`.
- `platforms/roc-abi`: extend `request::guarded` with an optional deadline and
  `Trap::Timeout(Duration)`, checked periodically in `allocate`/`reallocate`;
  add `request::mark_timeout` / `request::deadline`.
- `platforms/server/host`: apply `limits.request_timeout.unwrap_or(30s)` in
  `App::handle` (disabled by default inside `sim::World`), reject zero
  `request-timeout`, expose `request_deadline()` / `remaining_timeout()` for
  backend crates, enforce the deadline before hosted calls and on I/O cutoff,
  deliver completed responses with `tracing::warn!` if elapsed > timeout, map
  `Trap::Timeout` to `504 Gateway Timeout`, and log one sanitized
  `tracing::error!` line.
- `platforms/server/postgres`: cap pool wait, connect timeout, and per-query
  `statement_timeout` by `remaining_timeout()` using `SET LOCAL` inside
  transactions (including short transactions for standalone queries when the
  remaining budget is tighter than the session default), issued directly on the
  connection outside app SQL (`P303` unchanged).
- `platforms/server/mongo`: combine `max_time(remaining)` with client-side
  `tokio::time::timeout(remaining, ...)` on `mongodb`'s async `Client` across
  all operations, commit, and bounded abort on `MongoTransaction::rollback`.
- `platforms/server/http`: cap each outbound `Client::send` deadline by
  `remaining_timeout()` in addition to `self.timeout`.
- `src/punk/capabilities.zig`: reject zero duration for `request-timeout` in
  `punk.toml`.
- Tests:
  - Real Postgres CI test: slow query (`pg_sleep`) exceeding `request-timeout`
    answers `504` within limit + margin, rolls back an open transaction, leaves
    concurrent requests on other workers unaffected, and verifies a pooled
    connection's `statement_timeout` is not leaked to the next request.
  - Real Mongo CI test: slow operation exceeding `request-timeout` answers
    `504` within limit + margin, rolls back an open transaction, and leaves
    concurrent requests unaffected.
  - Host / ABI tests: allocating CPU-bound loop hits `Trap::Timeout` (`504`)
    with zero leaked bytes; finished response past deadline is delivered and
    logged as slow; outbound HTTP multiple-call budget cap; `Sim` runs without
    wall-clock deadline by default.
  - Hermit CI (`test/hermit.sh`): verify timeout behavior works on the Hermit
    unikernel as well.
- Docs: update `docs/security.md` (T4/T5), `platforms/server/README.md`, and
  `src/punk/llms.in.md` / `src/punk/llms.txt` to document `request-timeout`
  enforcement, the 30 s default, the "cut off, not nothing written" contract
  (pointing to `Db.transaction!`), ambit's slow-client bounds, and the
  non-allocating tail-recursion caveat.
