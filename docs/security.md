# punk-lang's security model

What punk promises about the safety of a program, and what it does not. For
each threat: who could cause it, which part of punk stands in the way, how far
that goes, and how we know (a test, a check, or only a design argument).

This is the honest version of the README's claims. When the README says
"if it compiles, it runs" or "the database keeps to the policy", this document
says under which conditions that is true. A claim that isn't backed here
shouldn't be made elsewhere.

This document tracks `main`, including the request boundary in
[ADR 0009](adr/0009-request-isolation.md). The known gaps section records
resolved findings and links their evidence.

## Contents

1. [Who we defend against](#who-we-defend-against)
2. [Trust boundaries](#trust-boundaries)
3. [The trusted computing base](#the-trusted-computing-base)
4. [Threats, one by one](#threats-one-by-one)
5. [Per deployment target](#per-deployment-target)
6. [Known gaps](#known-gaps)
7. [How the claims are checked](#how-the-claims-are-checked)

## Who we defend against

punk is built for programs that agents write and people review. That sets
the threat model. In order of how much punk is designed around them:

| Actor | Assumed to | punk's position |
|-------|-----------|-----------------|
| **A remote client** | send any bytes it likes to the server: malformed, huge, deeply nested, slow, many at once | Fully in scope. Nothing a client sends may get past the app's own authorization, read another user's data, or take the server down. |
| **A careless agent** (the main author of app code) | write code that compiles but is wrong: forgets a check, builds SQL from strings, logs a token, picks the wrong query, uses `crash` to get past a type error | Fully in scope. This is what the design rules, the types and the platform's capabilities are for: the mistake is a compile error, or its damage is bounded by something the agent doesn't control (row-level security, the sandbox). |
| **A misled or compromised agent** (prompt injection through an issue, a dependency, docs) | write code that tries to get around the rules on purpose | Partly in scope. The boundaries that hold against a careless agent should also hold against a deliberate one when they are enforced by something outside the app's code (the database, the kernel, the host). Rules enforced only by the compiler hold only as far as the compiler sees everything (see [gap 3](#gap-3-roc-modules-next-to-an-app-skip-the-punk-rules)). Code review is still needed for intent. |
| **A malicious package author** | publish a punk package that misbehaves | Partly in scope. A package is pure code (it can't reach a platform's effects on its own), pinned by hash. It can still compute the wrong answer, crash, or burn CPU. |
| **A compromised build machine or toolchain** | change the compiler, Roc, a Rust crate, a GitHub Action | Out of scope for the language; reduced by pinning (see [supply chain](#t8-the-supply-chain)). |
| **The operator** | runs the program, holds the secrets and the database owner role | Trusted. punk helps them (least privilege, a role that can't skip row-level security), but they can do anything. |

Business logic that is wrong but well-formed (a discount computed with the
wrong rate, an endpoint that is public but should not be) is not something a
type system can rule out. punk's answer there is tests (`expect` and `expect!`
effectful tests in the module, deterministic simulations on ambit's `sim`
backend, roadmap K5), and code that is short enough to review. That is a claim
about productivity, measured in K3, not a security promise.

## Trust boundaries

```
              untrusted                         trusted (reviewed by people)
   ┌──────────────────────────┐   ┌──────────────────────────────────────────────────┐
   │ client: bytes over TCP   │──▶│ ambit server (Rust): HTTP parsing, limits,       │
   └──────────────────────────┘ ① │ threads, a 503 when full                         │
                                  │   │                                              │
                                  │   ▼  ②                                           │
                                  │ punk host (Rust, platforms/server/host):         │
                                  │ Request/Response as Roc values (`ambit-roc-abi`),│
                                  │ checks the response, hosted effects              │
                                  └───┬─────────────────────────────────▲────────────┘
                                      │ ③ the app's entry point         │ hosted functions:
                                      ▼                                 │ the only effects
                        ┌───────────────────────────────┐               │
                        │ the compiled punk app         │───────────────┘
                        │ (agent-written; constrained   │
                        │ by types and design rules)    │
                        │ + packages (pure, hash-pinned)│
                        └───────────────────────────────┘
                                                        ④ ▼ SQL / BSON
                                  ┌──────────────────────────────────────────────────┐
                                  │ Postgres: the app's role, row-level security     │
                                  │ Mongo: the collections the wiring allows         │
                                  └──────────────────────────────────────────────────┘
   ⑤ around all of it: the process sandbox (Landlock + seccomp on Linux),
      the container (distroless, non-root), or the unikernel and its VMM.
   ⑥ before all of it: the build (punk compiler, Roc, Zig, Cargo, packages).
```

| # | Boundary | Who is on the other side | What crosses it | What guards it |
|---|----------|--------------------------|-----------------|----------------|
| ① | network → ambit | a client | HTTP/1.1 bytes | ambit's bounded server: 16 KiB head, 64 headers, 1 MiB body, `Content-Length` only (no chunked), one request per connection, 10 s per read, 30 s per connection, a fixed number of threads and a queue that answers 503 |
| ② | ambit → host | parsed request | method, path, query, headers, body | the host copies them into Roc values; nothing of the connection reaches the app |
| ③ | host ↔ app | agent-written code | Roc values over the C ABI, both ways | the app can only call the hosted functions the platform declares (`Kv`, `Clock`, `Random`, `Config`, `Secret`, `Log`, `Postgres`, `Mongo`); the response is checked (status, header names and values) before it is sent |
| ④ | host → database | SQL and BSON from the program | statements with parameters | SQL is a literal (P301) checked against the tables (P303) or generated by the query language (P401-P405); the app's role can't skip row-level security; Mongo collections are allow-listed by the wiring and every value is sent as `$eq`/`$set` data |
| ⑤ | process → OS | the whole process | syscalls | ambit's `Lockdown`: only the granted files and ports, no `execve`, no ptrace, mount, namespaces, bpf, io_uring |
| ⑥ | source → binary | compiler, Roc, crates, packages | code | pinning by commit and hash; see T8 |

At boundary ③, the host enforces which effects the app can call and checks
what it returns. A Roc trap within a request ends that request. T4 describes
the remaining process-wide failures.

## The trusted computing base

If any of these is wrong, a promise below can break without the app doing
anything wrong. They are the parts to review, test and keep small.

| Component | Where | Why it is trusted | Size class |
|-----------|-------|-------------------|------------|
| punk translator and checks | `src/punk/` (`translate.zig`, `rules.zig`, `query.zig`, `rawsql.zig`, `migrate.zig`) | the design rules, the SQL the query language generates, the RLS policies | Zig, ~15k lines |
| Roc compiler, at a pinned commit | eelcoh/roc `punkroc` | type checking, code generation, the builtins (`Str`, `List`, numbers) | large; upstream moves fast |
| Roc ABI | `ambit-roc-abi` (`eelcoh/ambit` `roc/abi` at the pinned commit) | Roc layouts, refcounts, allocation accounting and request isolation | Rust and assembly |
| Platform hosts | `platforms/*/host`, `platforms/server/{postgres,mongo}` | every effect, the RLS settings, the response checks, the secret | Rust |
| Platform modules | `platforms/*/*.roc` | the types the app sees (`Secret` is opaque, `Sql.Query` only from a literal) | Roc |
| ambit | eelcoh/ambit at a pinned commit | HTTP server and its limits, capabilities, `Lockdown` | Rust; its own `attack-surface.md` |
| The wiring of an app | `.punk/host/src/main.rs` in a new server | which capabilities, which database role, which port; written by `punk new`, reviewed by people | a few dozen lines |
| Rust dependencies | `Cargo.lock` of each app | TLS (rustls, ring), the Postgres and Mongo drivers, HMAC | large |
| Postgres | the database | enforces row-level security | external |

Not in the TCB: the app's own code, and punk packages. That's the point: the
design is that a mistake there is caught or contained by the parts above.

## Threats, one by one

Each threat says: **promise** (what punk guarantees), **how** (the
mechanism), **not covered** (the limits, said plainly), and **evidence**.

### T1. Misusing an API

An agent calls something in a way that compiles in most languages but is a
bug: SQL built from strings, a query on a column that doesn't exist, comparing
an id of one kind with another, `crash` to get past a type error.

- **Promise.** In `.punk` code these are compile errors with a code:
  `crash`/`dbg` outside tests (P101, P102), non-literal SQL (P301), raw SQL
  naming unknown tables or columns or with parameters of the wrong type
  (P303), Mongo names that aren't literals (P302), query-language errors
  (P401-P405). Types do the rest: a `Secret` is opaque, `type LinkId = LinkId
  Uuid` can't be compared with a `UserId` in a query (P403).
- **How.** The punk check layer (`src/punk/rules.zig`) on the source, then
  Roc's type checker on the translation.
- **Not covered.**
  - Roc modules (`.roc`) next to an app were not checked by the punk rules
    at all ([gap 3](#gap-3-roc-modules-next-to-an-app-skip-the-punk-rules)).
    Now importing one is an error (P103); Roc code comes in as a package,
    which can't import the platform. The Roc modules of a package are still
    not read by the punk rules: they can `crash`, but not reach effects.
  - Postgres checks columns within subqueries and `WITH` at prepare time.
  - `Secret.fromText` is only allowed inside `expect` and `expect!` tests
    (P105), so a key can't be written into the program itself.
- **Evidence.** Golden tests per rule (`test/golden/`), translator unit
  tests. Bypass attempts in this document.

### T2. Unauthorized data access

A request reads or changes rows it shouldn't: another user's notes, a table
it should only read.

- **Promise (Postgres).** A `table` declares who may read, insert, update and
  delete (P401). Each policy becomes a Postgres row-level security policy with
  `ENABLE` and `FORCE ROW LEVEL SECURITY`, so it holds for every statement,
  including raw SQL, whatever the app's code does. The app connects as a role
  of its own: `Postgres::new` refuses a superuser or a role with `BYPASSRLS`.
  The tables are owned by another role (`Owner`), which the app never holds.
  `Db.runAs! user query` puts the user's fields in transaction-local settings
  (`set_config('punk.user_id', ..., true)`); they end with the transaction, so
  the next query on the pooled connection is nobody's.
- **Promise (Mongo).** Only the collections the wiring allows, each read-only
  or read-write (`Mongo::allow`); any other is error 13. Field names are
  literals (P302) and values are always data (`$eq`, `$set`), so request data
  can't become an operator (no `$where` injection).
- **Not covered.**
  - Who the user is comes from the app: it verifies the token (punk-jwt) and
    passes the user to `Db.runAs!`. A query run with `Db.run!` instead runs as
    nobody, which fails closed for policies that look at the user, but a
    policy of `everyone` is open to all. The compiler checks that `runAs!` is
    used only where a policy looks at the user (P404), not that it is used
    everywhere it should be.
  - Mongo applies access at the collection level. The app supplies
    authorization within each collection. Choose Postgres when the
    database should enforce row policies.
  - Kv is one store per app. [#162](https://github.com/eelcoh/punk/issues/162)
    tracks per-user namespaces.
- **Evidence.** `platforms/server/postgres/src/tests.rs`
  (`a_role_that_skips_row_level_security_is_refused`, the transaction-setting
  tests), the notes tutorial's tests with two users.

### T3. Leaking secrets

A key, password or token ends up in a log, an error message or a response.

- **Promise.** A secret read from the settings (`Config.secret`,
  `Config.signingKey`) is a `Secret`: an opaque type with no way back to text.
  `Str.inspect` and `dbg` show `<secret>`. A named secret can be used in an
  outbound HTTP header when `[capabilities.http.secret-origins]` grants its
  setting to that exact HTTPS origin. The host resolves the credential
  after authorizing the origin and materializes it for the wire request.
  Diagnostics omit credential values, and simulated requests record only
  the names of secret fields. The authorized service receives the
  credential and controls its response. [ADR 0005](adr/0005-outbound-http-capability.md#amendment-for-secret-request-headers)
  `Secret.matches` compares a secret with candidate text. HMAC signing and
  verification keep the key in the host. A signing key shorter than
  32 bytes stops the server at start. The app sees the variables that its
  `Settings` names. The connection strings stay in the wiring.
- **Not covered.** A token the *client* sends (a bearer token) is a plain
  `Str` and can be logged by mistake. The process environment holds the
  secrets in clear text, readable by the same OS user (`/proc/<pid>/environ`).
  On Hermit, database credentials (`DATABASE_URL`, `DATABASE_OWNER_URL`,
  `MONGO_URL`) and `SETTINGS` are no longer accepted on the kernel command line
  (`-append` secrets fail closed at startup): `unikernel.sh` delivers them
  once at startup via `libexec/punk-secrets` (`PUNK_SECRETS_URL=http://10.0.2.100/secrets`)
  over QEMU `guestfwd` backed by a `0600` Unix domain socket (returning
  `410 Gone` after the first fetch, with `HERMIT_LOG_LEVEL_FILTER=Warn` and
  `LOADER_LOG=warn` still the default). The loader also implements
  Firecracker's MMDS v2 session-token exchange (`169.254.169.254`); live
  Firecracker MMDS clearing (`#233`) remains a separate follow-up. Secrets
  still live in the VMM host user's memory during launch, so treat the host
  user as trusted. Rust's memory is not zeroed after use (aside from
  `libexec/punk-secrets` zeroing its input and JSON buffers).
- **Evidence.** Accessing the field of a `Secret` from punk is a type error
  ("This is not a record"), checked while writing this document. Unit tests in
  `platforms/server/host/src/hermit_secrets.rs` and `src/punk/secrets_cli.zig`,
  plus `test/hermit.sh` and `test/hermit-mongo.sh`, verify that `/proc/<pid>/cmdline`
  and VM serial logs contain no passwords or keys, that `-append` secrets,
  missing `PUNK_SECRETS_URL`, missing required bundle keys, and revoked
  channels (`410 Gone`) fail closed, and that the `0600` Unix socket unlinks on
  first fetch.

### T4. Exhaustion and crashes (availability)

A client makes the server slow, or stops it.

- **Promise.** ambit bounds what a client can make the server read (boundary
  ①). A full queue answers 503. Postgres defaults to a 30 s
  `statement_timeout`. The server rejects bodies above 1 MiB with 413 and
  can lower that limit with `request-body`. Each incoming request runs under
  a deadline (`request-timeout`, default 30 s): the host propagates the
  remaining budget to Postgres (`SET LOCAL statement_timeout`, pool wait, and
  connect timeout), Mongo (`max_time` and client-side `tokio::time::timeout`),
  outbound HTTP (sharing one request budget across calls), and cooperative
  checks in Roc heap allocations.
- **Request isolation.** An integer overflow, a Roc trap, exceeding
  `request-memory`, or exhausting a worker's owned 2 MiB stack in Roc code on
  Linux ends the affected request with a 500; being cut off at
  `request-timeout` ends it with a 504 (`Gateway Timeout`). The host logs the
  failure, frees the request's remaining Roc allocations, and rolls back
  any open Postgres or Mongo transaction. Other requests continue. A hosted
  function can finish constructing a result after exceeding a limit: a
  `request-memory` breach fails at the next Roc allocation or when the
  handler returns, while a handler that completes past `request-timeout`
  without hitting a cutoff delivers its finished response and logs a warning.
  [ADR 0009](adr/0009-request-isolation.md) ·
  [ADR 0010](adr/0010-incoming-request-timeout.md) ·
  [ADR 0011](adr/0011-linux-request-stack-overflow.md)
- **Bounded operations.** JSON nesting is capped at 128 levels. Integer
  `+`, `-`, `*`, `//`, `%`, `modBy` and `remainderBy` trap on overflow or a
  zero divisor, and `MIN // -1` traps too (ending only that request with a
  500 under ADR 0009); `MIN % -1` returns 0. `Int.checkedAdd`, `checkedSub`,
  `checkedMul`, `checkedDiv` and `checkedRem` return errors the app can
  handle. Nonpositive counts give an empty list for `List.take`, the original
  list for `List.drop`, and empty text for `String.repeat`.
  [JSON nesting #74](https://github.com/eelcoh/punk/issues/74) ·
  [Arithmetic and counts #100](https://github.com/eelcoh/punk/issues/100)
- **Limits.** On Linux x86-64 and AArch64, native servers preallocate a 2 MiB
  owned stack with a `PROT_NONE` guard per worker and guard every Roc-to-host
  entry point behind a disarming assembly shim: Roc stack exhaustion recovers
  to a 500, while faults inside hosted functions or `roc_alloc`, faults
  outside the worker guard, and non-request overflows remain fatal
  ([ADR 0011](adr/0011-linux-request-stack-overflow.md)). Hermit x86-64 does the
  same with a patched kernel (a guarded-stack call and a `#PF` hook,
  `platforms/server/hermit/vendor/hermit-rs`): an overflow in Roc frames answers
  500, any other page fault still stops the task
  ([ADR 0011, Hermit amendment](adr/0011-linux-request-stack-overflow.md#amendment-hermit-x86-64),
  `test/hermit-stack.sh`). On macOS, stack overflow remains process-fatal. A trap during startup or
  a host allocation failure also stops the process. A pure non-allocating CPU
  loop in Roc code does not cross a hosted call or allocation check, so it
  holds its worker until it finishes or traps. Rate limiting per client
  belongs at a proxy or other deployment boundary.
  [Stack overflow #157](https://github.com/eelcoh/punk/issues/157)
- **Evidence.** ambit's `limits_and_rejections` and Hermit acceptance tests,
  the server host's request-body, timeout, and entry-shim completeness tests,
  `ambit-roc-abi`'s guard-page recovery and fatal-signal subprocess tests, the
  Postgres, Mongo, and outbound HTTP deadline tests, and `test/server-abi` for
  overflow, stack exhaustion with transaction rollback, memory limits, request
  timeouts (CPU loops, Postgres and Mongo cancellation with rollback),
  concurrent requests, and allocation cleanup.

### T5. Malicious or compromised app code

The app's code itself tries to do harm: read files, open connections, run a
program, exfiltrate data.

- **Promise.** There is no API for arbitrary I/O. A punk app can only call the
  hosted functions of its platform; there is no file, process, environment, or
  unrestricted network access on the server platform, and no FFI from punk.
  Outbound HTTP (`Platform.HttpClient`, ADR 0005) is disabled by default
  (`NoHttpClient`) and gated by `[capabilities.http]` exact-origin allow-lists
  (`punk-server-http` resolves DNS once, rejects private/loopback IPs by
  default, unconditionally blocks link-local/metadata ranges including
  `169.254.0.0/16`, `fe80::/10`, their IPv4-mapped/NAT64 equivalents, and
  `10.0.2.100` even when `allow_private_ips(true)` is set, refuses automatic
  redirects, and caps timeouts and response sizes). On Linux the wiring also
  locks the process (ambit's
  `Lockdown`): Landlock allows only the files and ports granted (the
  database's port, allowed outbound HTTP ports, the listening port), seccomp
  forbids `execve`, ptrace, mount, namespaces, bpf and io_uring. So even code
  that escaped the language (a compiler bug, a memory error in the ABI) can't
  reach much more than the app could anyway.
- **Startup window.** On Linux, the listener and request threads are locked
  before handling network input and answer only probes or empty 503 responses
  until startup completes, while the main thread still runs migrations
  unlocked with database owner credentials in the same address space.
- **Manifest grants and limits.**
  - The grants within the language are narrowed by the app's `punk.toml`
    (K6, rule P501): the clock, randomness, the log, the key-value store,
    files, each Postgres table with its operations, each Mongo collection, and
    each outbound HTTP origin (`[capabilities.http].allow`) have to be named
    there, or the code doesn't compile. A wider grant is a reviewed change to
    that file. `Owner::grant_from_capabilities` derives the Postgres app role's
    per-table `GRANT`s from `capabilities.json` (revoking broader and default
    privileges, and used by the `--db postgres` scaffold, the Postgres examples, and their
    test suites), and `punk_server_http::Client::from_capabilities_json`
    enforces the HTTP allow-list and derives its `Lockdown` port grants.
    The Postgres host validates and renders all query IR in the manifest
    before serving requests, including when grants are administered separately.
    Invalid IR stops startup with `P0502`. A compiled `Db` query uses the
    SQL rendered for its exact manifest encoding. Parameter binding and
    database policies apply to that statement.
    Every `server` app requires a `punk.toml` (rule P503 for inline `app`
    headers; header-moved apps already fail closed without one, and
    `punk review` fails closed too), while single-file `cli` and `tui` apps
    remain optional without a `punk.toml`.
    [ADR 0012](adr/0012-missing-punk-toml.md)
  - Server `[telemetry] otlp = true` is a separate host egress declaration:
    `punk check --schema` records `"telemetry": "otlp"` at the top level of
    `capabilities.json`, and `punk review` marks enabling it as a capability
    escalation with a deployment-configured destination. It does not grant
    app `HttpClient` access or authorize an endpoint at compile time. No
    endpoint or credentials belong in this declaration; those keys are
    rejected in `punk.toml`. Generated hosts install the subscriber separately
    from starting the exporter: startup resolves and validates the destination,
    then the native main-thread lockdown adds only its port before the worker
    starts. On Linux this grant permits connections to any address on the
    collector's port; the exporter pins the destination to the authorized
    collector address. With an absent/empty endpoint no worker or extra port
    is added.
    Private/loopback destinations require explicit opt-in, public destinations
    require HTTPS, and metadata/redirects are always refused. Authentication
    is host-only (secret bundle on Hermit), never app `SETTINGS` or boot args.
    Export queueing is bounded and non-blocking; shutdown flushes only after
    handler drain, with a two-second budget. Default scaffold logs avoid raw
    paths and receive correlated IDs. Postgres query child spans contain a fixed
    operation and canonical-shape ID, never SQL or values. Mongo children contain
    only fixed operation labels, never collection names, filters or documents;
    HTTP children contain only a bounded method, an origin host/port from the
    reviewed manifest, response status when received and fixed failure categories.
    They never contain URL paths, queries, bodies, headers or error messages.
    App context headers cannot override the host's fresh `traceparent`;
    `tracestate` and `baggage` are dropped, including with export disabled.
    Hosted HMAC verification increments only an accepted/rejected outcome
    counter, with no secret spans, names or values. Pure `Secret.matches`,
    signing and secret reads are not counted; see
    [verification metrics](../platforms/server/host/telemetry-verification.md).
    Pool checkout metrics carry only a fixed Postgres/Mongo backend label and
    duration, never connection strings, addresses, query text or values. They
    include startup/probe checkout activity without creating spans; see
    [pool checkout metrics](../platforms/server/host/telemetry-pools.md).
    See [ADR 0031](adr/0031-host-level-opentelemetry.md).
  - `punk check --schema` records `[limits]` in `capabilities.json`. The host
    checks `request-body` before calling the handler, applies
    `request-memory` to the Roc allocations of each request under
    [ADR 0009](adr/0009-request-isolation.md), and enforces `request-timeout`
    (default 30 s, zero rejected) across incoming request handling, Postgres,
    Mongo, outbound HTTP, and allocating Roc loops under
    [ADR 0010](adr/0010-incoming-request-timeout.md). Each outbound HTTP call
    is also capped at half of `request-timeout`, bounded between 1 ms and 10 s.
    `memory` is for the deployment to enforce as a process-wide or VM limit.
- **Not covered.**
  - Within its grants the app can do everything: read every row the policies
    let it read, write every collection the wiring allows, call allowed
    outbound HTTP origins, send any of it back in a response. Exfiltration
    *through the API it serves* or *to an explicitly allowed origin* is not
    something a sandbox can see. That is what the policies and review are for.
  - The sandbox depends on the target (see [per deployment target](#per-deployment-target)):
    none on macOS, best effort when the kernel lacks Landlock (`apply_or_warn`
    warns and runs), and inside a container it depends on the container's own
    seccomp profile allowing Landlock's syscalls.
  - Landlock limits TCP by port, not by host; UDP is not limited.
  - Firecracker MMDS clearing after startup remains to be wired with the
    Firecracker launcher (`#233`; [ADR 0026](adr/0026-hermit-secret-channel.md)).
- **Evidence.** ambit's lockdown tests (locked children that try what they
  mustn't), `Seccomp: 2` in the server's `/proc` status in ambit's
  acceptance run, and `punk-server-http` SSRF/redirect/allow-list tests
  (including `allow_private_ips(true)` blocks on metadata, link-local, and
  `10.0.2.100`).

### T6. Compiler and ABI faults

A bug in the translator, in Roc, or in the ABI breaks a guarantee without the
app doing anything wrong: wrong code, a use-after-free, a value read with the
wrong layout.

- **Promise.** None beyond "we test it". This is the TCB.
- **How it is contained.** All raw memory access is in one crate
  (`ambit-roc-abi` in `eelcoh/ambit` `roc/abi`), which mirrors Roc's `str.zig`/`list.zig` and asserts
  64-bit little-endian. A server checks that each request frees what it
  allocated (`thread_live_bytes`). Upstream Roc is merged only behind the
  golden tests and the server spec. The sandbox (T5) limits what a memory
  error could reach.
- **Remaining work.** A wider differential suite against equivalent
  programs belongs to the backend-independent conformance work.
  [#48](https://github.com/eelcoh/punk/issues/48)
- **Evidence.** Golden and translator unit tests. `test/fuzz.sh` exercises
  translation, formatting, `punk check --json` fixes, generated and raw SQL,
  and JSON. `ambit-roc-abi` unit tests exercise randomized allocation and
  Roc value round trips with leak checks.
  [Fuzz coverage #93](https://github.com/eelcoh/punk/issues/93)
- **Memory checker.** `sh test/memcheck.sh` runs compiled punk apps under
  valgrind (memcheck) and fails on any invalid read, write or free, or use
  of uninitialised memory: the test binaries of the Element fixtures
  `test/ui/inputs` and `test/ui/nested-edit` (the regression test of #338),
  `examples/catalog`, the `examples/shortener` server (its spec and
  simulations, with JSON) and the server ABI test (`test/server-abi`, with
  nested documents). They are built for the dynamically linked glibc target,
  because valgrind sees no allocations in a static musl build. Two checks
  keep the check honest: each binary must show allocations, and a canary
  test that frees a Roc allocation twice (`roc_dealloc`) must fail. Leaks at
  exit are reported but don't fail it. Suppressions live, explained, in
  `test/memcheck/valgrind.supp` (none so far). The `memcheck` job in
  `punk.yml` runs it on PRs that touch the Roc pin, the translator or
  its emitters (`src/punk/*.zig`), `src/punk/roc/` or a platform, on every push to `main`, on the scheduled
  runs, and in the upstream Roc sync before the pin moves. Limits: it only
  sees the paths these tests take; it does not follow child processes
  (the stack-overflow tests of `test/server-abi` run a child) or the Hermit
  build; the canary goes through the host's allocator functions, not through
  code that Roc generated; and the Postgres and Mongo tests of
  `test/server-abi` are skipped there (no database services).

### T7. HTTP-level attacks

Request smuggling, header injection, response splitting.

- **Promise.** One request per connection and no chunked bodies, so there is
  nothing to desynchronize. The host checks every response: a status outside
  100-999, or a header name or value HTTP can't carry (a line break), turns
  the response into a 500, so request data can't inject a header.
- **Deployment.** The server speaks HTTP/1.1. Use a load balancer, ingress,
  or proxy to terminate TLS. The app owns CORS, CSRF, cookies and content types.
- **Evidence.** ambit's `limits_and_rejections` and
  `to_http_passes_valid_response_and_rejects_bad_status_or_headers` in the
  server host.

### T8. The supply chain

A dependency, the compiler or the toolchain is replaced or changes under us.

- **What is pinned.**
  - Roc: a commit of eelcoh/roc and its Zig package hash (`build.zig.zon`).
  - ambit: a commit (`rev =` in each `Cargo.toml`).
  - Rust crates: `Cargo.lock`; the container build uses `--locked`.
  - The Hermit server launcher verifies SHA-256 for the loader source archive
    (downloaded by commit) and the versioned Hermit Rust standard library
    before extracting either archive.
  - The crates patched for Hermit, and the Hermit kernel itself
    (`hermit-rs` 0.13.2 with punk's stack-guard patch), are vendored in the
    repository (`platforms/server/hermit/vendor`), with what changed listed.
    The kernel's own crate dependencies are still fetched by Cargo when it
    is built.
  - punk packages: by URL with the BLAKE3 hash of the bundle in the URL; the
    download is checked against it.
  - punk itself: the `Dockerfile` written by `punk new server` pins both its
    `rust` build image and `gcr.io/distroless/static-debian12:nonroot` runtime
    image by multi-arch OCI digest (`@sha256:...`), pins `PUNK_VERSION` and
    `PUNK_INSTALL_SHA256` (verifying `install.sh` by SHA-256 before running
    it, failing closed if unset), and `install.sh` checks the release archive
    against `SHA256SUMS`.
  - punk's host crates (`platforms/cli/host`,
    `platforms/server/{host,http,postgres,mongo,hermit}`, `platforms/tui/host`,
    and `platforms/cli/hermit`'s report) run `cargo ambit check` (from the
    pinned `eelcoh/ambit` commit) in CI (`sh test/ambit.sh`), and `ambit-roc-abi`
    runs the same checks in `eelcoh/ambit`'s `roc/` workspace: `cackle.toml`
    enforces per-crate `unsafe` and std API permissions inside Bubblewrap, and
    committed `attack-surface.md` reports cover Linux and Hermit targets
    (including the four vendored crates under `platforms/server/hermit/vendor`),
    failing CI on any new or changed direct or transitive dependency.
  - GitHub Actions across `.github/workflows/`, `.github/actions/`, and the
    package release template (`tools/new/package/release.yml`) are pinned by
    full commit SHA, and the CI Postgres service image in `punk.yml` is pinned
    by digest. `.github/dependabot.yml` schedules weekly update PRs (with a
    3-day cooldown) for `github-actions` and `docker`.
- **Known vulnerabilities.** `.github/workflows/rust-audit.yml` checks
  every committed Rust lock file (`Cargo.lock` and the `Cargo.lock.in`
  templates of `punk new`, found with `git ls-files`) against the RustSec
  advisory database with `cargo audit` (pinned by version and SHA-256). It
  runs on PRs that change a lock file, a manifest or a `vendor/` directory,
  and weekly; the weekly run keeps one open issue, "Rust dependency
  advisories (weekly scan)", up to date. `cargo audit` skips path
  dependencies, so the crates vendored for Hermit are also checked by their
  upstream crates.io name and version. The vendored Hermit kernel is checked
  that way too, and the same run reads the published GitHub advisories for
  `hermit-os/kernel`, `hermit-os/hermit-rs` and the `hermit`/`hermit-kernel`
  crates. A vulnerability fails the check unless
  `.github/rust-audit-exceptions.toml` lists it with a reason and a review
  date (optionally for named lock files only); an expired exception fails
  it too. Unsound and unmaintained crates are reported without failing.
  `sh test/rust-audit.sh` proves that a vulnerable registry crate, a
  vulnerable vendored crate and an expired exception fail it.
- **Not covered.**
  - The vulnerability check knows only published advisories, and it matches
    a vendored crate by the upstream version it was copied from: a bug that
    punk's own patch adds, or an advisory fixed upstream only in a later
    version than the advisory states, is not seen. It reads lock files, so a
    lock file that over-approximates (the Hermit kernel's also locks its
    `xtask` tool) needs a judgement, recorded as an exception. ambit's
    dependencies are covered through punk's lock files; ambit's own lock
    files are not scanned yet (a follow-up in eelcoh/ambit).
  - `SHA256SUMS` comes from the same release as the archive: it catches a
    broken download, not a replaced release tag (though `install.sh` itself
    is pinned by SHA-256 in the `Dockerfile`).
  - OS packages installed with `apt-get` in the `Dockerfile` build stage and
    `@vscode/vsce@3` in `release.yml` are not pinned by hash.
  - `cackle` analyses the Linux host build; Hermit-only crates (such as the
    `hermit` kernel crate itself) are listed in `attack-surface.md` as not
    checked by cackle.
  - The compiler accepts package URLs pinned by hash. A trusted package
    allowlist is tracked in [#112](https://github.com/eelcoh/punk/issues/112).
- **Evidence.** CI builds with `--locked`; `sh test/ambit.sh` runs
  `cargo ambit check` (`cargo acl` + `attack-surface.md`) across all host
  crates; `test/new.sh` and `tools/release/try.sh` check the pinned
  `Dockerfile` digests and `PUNK_INSTALL_SHA256`; the package hash check in
  the bundle loader.

## Per deployment target

The same app runs in three ways. What the platform around it adds:

| | native (Linux) | native (macOS) | container (`punk new` Dockerfile) | Hermit unikernel |
|---|---|---|---|---|
| Process sandbox | Landlock + seccomp (`Lockdown`), enforced on kernels with Landlock; otherwise a warning | none (`apply_or_warn` warns) | the image: distroless, no shell, non-root user; plus `Lockdown` inside when the container's seccomp profile allows Landlock | no syscalls in the usual sense: the app and the kernel are one image in one address space |
| What else is reachable | what the OS user can reach, minus the lock | what the OS user can reach | only what's in the image (the binary and CA certificates) | only what's compiled in: TCP and the network driver; no file system, no shell, no other programs |
| Isolation from the host | the kernel | the kernel | the kernel + namespaces | the VMM: Firecracker in deployment. QEMU, for local use and CI only, is a lot of device-emulation code and not part of the claim |
| Memory protection between app and kernel | yes | yes | yes | no: a memory error in the app can reach the unikernel's kernel (but not outside the VM) |
| Secrets | environment variables | environment variables | environment variables (`docker run -e`) | delivered once at startup over HTTP from `PUNK_SECRETS_URL` (`libexec/punk-secrets` `0600` Unix socket + QEMU `guestfwd` revoked on first fetch, `410 Gone` after, or Firecracker MMDS v2 `169.254.169.254`); `-append` secrets fail closed with no fallback; secrets remain in the VMM host user's memory during launch ([ADR 0026](adr/0026-hermit-secret-channel.md), [#243](https://github.com/eelcoh/punk/issues/243)) |
| Database TLS | rustls, required by default for a remote database. TLS connections verify the certificate against bundled roots, or exclusively `sslrootcert=<file>` or `DATABASE_CA` (base64 PEM, replaces bundled roots; setting both is a startup error). | same | same | same, using bundled trust roots or a custom CA embedded at build time from `ca.pem` or `DATABASE_CA` (replaces bundled roots; [ADR 0019](adr/0019-hermit-database-ca.md)). |
| Postgres client authentication | Optional mTLS for app and owner connections via `sslcert` and `sslkey` PEM paths or base64 PEM in `DATABASE_CLIENT_CERT` and `DATABASE_CLIENT_KEY`. TLS is required with an identity, and startup diagnostics omit key material. | same | same | Base64 PEM `DATABASE_CLIENT_CERT` and `DATABASE_CLIENT_KEY` only, both through the secret channel (ADR 0026); `sslcert`/`sslkey` files and a certificate on `-append` fail at startup ([#195](https://github.com/eelcoh/punk/issues/195)). |
| Entropy | OS | OS | OS | RDSEED; the image refuses to run without it |
| Mongo | yes | yes | yes | [#151](https://github.com/eelcoh/punk/issues/151) |
| Restart after a crash | whatever runs it (systemd) | whatever runs it | the orchestrator | whatever starts the VM |

In short: on Linux, in a container and on Hermit, a compromised app is
contained to its grants. On macOS it isn't: that is a development target, not
a deployment one. For Hermit the deployment target is Firecracker; QEMU is for
local use and CI ([ADR 0020](adr/0020-microvm-deployment.md#amendment-two-deployment-routes)).

## Known gaps

These findings describe earlier failures. Their fixes are part of `main`.
The remaining availability and deployment gaps are linked under T4, T5,
and T8.

### Gap 1. A small JSON body stops the server

`Json.Value.parse` treats nesting deeper than 128 levels as a parse error.
[#74](https://github.com/eelcoh/punk/issues/74)

### Gap 2. Raw SQL can change who the database thinks the user is

P303 and the Postgres host reject SQL that changes session settings or the
role. The host checks both generated and raw SQL before it reaches Postgres.
[#75](https://github.com/eelcoh/punk/issues/75)

### Gap 3. Roc modules next to an app skip the punk rules

P103 rejects imports of adjacent `.roc` modules. Roc dependencies use the
package boundary.
[#76](https://github.com/eelcoh/punk/issues/76)

### Gap 4. Integer overflow stops the server

`+`, `-` and `*` still trap on overflow. The request boundary turns the trap
into a 500. [ADR 0009](adr/0009-request-isolation.md)
`punk check` lists the operations that can trap, and `[arithmetic]` in
`punk.toml` makes them an error (P107) in the modules a project chooses. That
covers those modules' own code, not what they call in a package, the platform
or the database. [ADR 0036](adr/0036-strict-arithmetic.md)

### Logging

The server sanitizes `Log` messages and request trap diagnostics. The CLI
and TUI hosts, which expose runtime diagnostics instead of an app `Log`
module, use the same sanitizer. CR, LF, other control characters, and
Unicode line separators are escaped. The CLI's stdout and stderr effects
continue to write program output as supplied.
[Server log sanitizing #89](https://github.com/eelcoh/punk/issues/89)

## How the claims are checked

- **The rules**: a golden test per rule and code (`test/golden/`), and from
  now on a bypass test per gap above that must fail to compile (or, for the
  runtime ones, must not stop the server).
- **Row-level security**: the Postgres tests in
  `platforms/server/postgres/src/tests.rs`, against a real database in CI.
- **The sandbox**: ambit's lockdown tests and acceptance runs.
- **Fuzzing**: `test/fuzz.sh` for the translator, formatter, fixes, SQL
  checks and JSON. The SQL property tests verify that generated queries
  keep values in parameters. `cargo test` in `ambit-roc-abi` covers the
  allocator and Roc value handling.
- **Simulations**: `expect!` tests and `Sim.together!` deterministic
  simulations on ambit's `sim` backend (K5).

When a claim in the README changes, this document changes in the same pull
request.
