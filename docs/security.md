# punk-lang's security model

What punk promises about the safety of a program, and what it does not. For
each threat: who could cause it, which part of punk stands in the way, how far
that goes, and how we know (a test, a check, or only a design argument).

This is the honest version of the README's claims. When the README says
"if it compiles, it runs" or "the database keeps to the policy", this document
says under which conditions that is true. A claim that isn't backed here
shouldn't be made elsewhere.

Status: first version (roadmap goal K2, November 2026), written against
punk v0.1.5 and ambit `d039ab5`. The findings in "Known gaps" were found
while writing it, by trying to get around the rules; each one has an issue.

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
                                  │ Request/Response as Roc values (roc-abi),        │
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

The boundary that matters most for punk's claims is ③: the app is the
untrusted-but-constrained part, and everything punk promises comes from what
it *can't* do there. The boundary that is weakest today is the inside of ③
itself: a crash in the app used to take down the host with it; now it ends
only its request, except for a stack overflow (see T4).

## The trusted computing base

If any of these is wrong, a promise below can break without the app doing
anything wrong. They are the parts to review, test and keep small.

| Component | Where | Why it is trusted | Size class |
|-----------|-------|-------------------|------------|
| punk translator and checks | `src/punk/` (`translate.zig`, `rules.zig`, `query.zig`, `rawsql.zig`, `migrate.zig`) | the design rules, the SQL the query language generates, the RLS policies | Zig, ~15k lines |
| Roc compiler, at a pinned commit | eelcoh/roc `punkroc` | type checking, code generation, the builtins (`Str`, `List`, numbers) | large; upstream moves fast |
| Roc ABI | `platforms/roc-abi` | the only crate that reads Roc's memory: layouts, refcounts, who frees what | Rust, ~460 lines, `unsafe` |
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
  - P303 reads SQL by hand-written rules, not a full parser: a column inside
    a subquery or `WITH` is left to Postgres when the statement is prepared.
    It does not look at *what* the SQL does, only at the names and
    parameters ([gap 2](#gap-2-raw-sql-can-change-who-the-database-thinks-the-user-is)).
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
  - Until the fix of [gap 2](#gap-2-raw-sql-can-change-who-the-database-thinks-the-user-is),
    raw SQL could change the identity setting, and it outlived the request.
    Now P303 and the host both refuse SQL that changes settings or the role.
  - Mongo has no per-row policy: authorization inside an allowed collection is
    the app's code. This is the main difference between the two databases and
    the reason Postgres is the default.
  - Kv has no namespaces per user; it is one store for the app.
- **Evidence.** `platforms/server/postgres/src/tests.rs`
  (`a_role_that_skips_row_level_security_is_refused`, the transaction-setting
  tests), the notes tutorial's tests with two users.

### T3. Leaking secrets

A key, password or token ends up in a log, an error message or a response.

- **Promise.** A secret read from the settings (`Config.secret`,
  `Config.signingKey`) is a `Secret`: an opaque type with no way back to text.
  `Str.inspect` and `dbg` show `<secret>`. It can only be compared in constant
  time (`Secret.matches`, which does reveal whether the lengths differ) or
  handed to the host (`Secret.verifyHmacSha256!`, where the key stays in
  Rust). A signing key shorter than 32 bytes stops the server at start. The
  app sees only the environment variables its `Settings` names, nothing else
  of the environment. The connection strings stay in the wiring; the app never
  sees them.
- **Not covered.** A token the *client* sends (a bearer token) is a plain
  `Str` and can be logged by mistake. The process environment holds the
  secrets in clear text, readable by the same OS user (`/proc/<pid>/environ`).
  Rust's memory is not zeroed after use.
- **Evidence.** Accessing the field of a `Secret` from punk is a type error
  ("This is not a record"), checked while writing this document.

### T4. Exhaustion and crashes (availability)

A client makes the server slow, or stops it.

- **Promise.** ambit bounds what a client can make the server *read*: sizes,
  counts and time (boundary ①). When all workers are busy, new connections get
  503 instead of piling up. Each SQL statement has a 30 s `statement_timeout`
  by default. A Rust panic in a handler becomes a 500.
- **Not covered.** This is the weakest part today.
  - **A trap in the app ends that request with a 500** ([ADR 0009](adr/0009-request-isolation.md)):
    an integer overflow, `crash`, or more Roc memory than `request-memory`.
    The host calls the app inside a request boundary; a trap jumps back to
    it, the host frees everything the request allocated and answers
    `500 internal error`, and logs the trap. The worker, the process and the
    other requests carry on. The boundary is a few lines of assembly in
    `punk-roc-abi` (x86-64 and AArch64; Linux, macOS and Hermit alike), and is
    tested with overflowing requests and requests over the memory limit on
    many threads, checking that nothing leaks (`test/server-abi`).
  - What still stops the whole process:
    - **Deep recursion in app code** on input-sized data (a non-tail-recursive
      function over a list from the request): a stack overflow is not caught
      yet (follow-up of ADR 0009).
    - **A trap outside a request**: at startup, while checking the settings.
    - **The machine running out of memory** (the allocator fails). Set
      `request-memory` under `[limits]` in `punk.toml` so that one request
      can't get that far; `memory` there is the whole process, for the
      deploy, and the host doesn't apply it.
  - Things a client could reach before, and what they do now:
    - **Deep nesting in JSON**, until [gap 1](#gap-1-a-small-json-body-stops-the-server)
      was fixed: the parser recursed once per level, and a worker thread has a
      256 KiB stack. About 400 levels of `[` (an 800-byte body) overflowed it.
      Now 128 levels is the limit.
    - **Integer overflow.** `+`, `-` and `*` on integers trap on overflow
      (Roc's meaning, kept on purpose: a 500 is better than a wrong number
      that looks right). The request answers 500. `//`, `%`, `modBy` and
      `remainderBy` don't trap: by zero they give 0, `MIN // -1` gives `MAX`,
      and `% -1` gives 0. `Int.checkedAdd` and friends are there for code
      that wants to handle overflow itself.
    - **Negative counts**, until #100: `List.take`, `List.drop` and
      `String.repeat` turned a negative `Int` into a huge unsigned count, and
      `String.repeat` then ran out of memory. A count of 0 or less now gives
      `[]`, the whole list or `""`.
    - **Large allocations** driven by input (`List.repeat x n` with `n` from
      the request): with `request-memory` the request answers 500 when it
      holds more Roc memory than that. Inside a hosted function (building its
      result) the allocation goes ahead and the request is marked; it ends at
      its next allocation, or answers 500 when it returns.
  - A handler that loops for a long time holds its worker: there is no CPU
    time limit per request, only per I/O. Enough of them and the server answers
    503 to everyone.
  - No rate limit per client; that belongs in front of the server today (a
    proxy, the platform's limits). The body of a request is at most 1 MiB
    (ambit's `MAX_BODY`, 413 above it); `request-body` in `punk.toml` can only
    lower that, and `punk check` refuses a higher one.
- **Evidence.** ambit's `limits_and_rejections` test; ambit's 200-concurrent
  test on hermit (187 × 201, 13 × 503, VM stays up). The crashes above were
  reproduced against `examples/shortener` built with v0.1.5.

### T5. Malicious or compromised app code

The app's code itself tries to do harm: read files, open connections, run a
program, exfiltrate data.

- **Promise.** There is no API for arbitrary I/O. A punk app can only call the
  hosted functions of its platform; there is no file, process, environment, or
  unrestricted network access on the server platform, and no FFI from punk.
  Outbound HTTP (`Platform.HttpClient`, ADR 0005) is disabled by default
  (`NoHttpClient`) and gated by `[capabilities.http]` exact-origin allow-lists
  (`punk-server-http` resolves DNS once, rejects private/loopback/link-local/
  metadata IPs by default, refuses automatic redirects, and caps timeouts and
  response sizes). On Linux the wiring also locks the process (ambit's
  `Lockdown`): Landlock allows only the files and ports granted (the
  database's port, allowed outbound HTTP ports, the listening port), seccomp
  forbids `execve`, ptrace, mount, namespaces, bpf and io_uring. So even code
  that escaped the language (a compiler bug, a memory error in the ABI) can't
  reach much more than the app could anyway.
- **Not covered.**
  - Within its grants the app can do everything: read every row the policies
    let it read, write every collection the wiring allows, call allowed
    outbound HTTP origins, send any of it back in a response. Exfiltration
    *through the API it serves* or *to an explicitly allowed origin* is not
    something a sandbox can see. That is what the policies and review are for.
  - The grants within the language are narrowed by the app's `punk.toml`
    (K6, rule P501): the clock, randomness, the log, the key-value store,
    files, each Postgres table with its operations, each Mongo collection, and
    each outbound HTTP origin (`[capabilities.http].allow`) have to be named
    there, or the code doesn't compile. A wider grant is a reviewed change to
    that file. `Owner::grant_from_capabilities` derives the Postgres app role's
    per-table `GRANT`s from `capabilities.json` (revoking broader and default
    privileges, and used by the `--db postgres` scaffold, the Postgres examples, and their
    test suites), and `punk_server_http::Client::from_capabilities_json`
    enforces the HTTP allow-list and derives its `Lockdown` port grants. Not
    yet: an app without a `punk.toml` is not checked, and of the `[limits]`
    the host applies only `request-memory`, `request-body`, and outbound HTTP
    `request-timeout` (`memory` and incoming `request-timeout` are for the
    deploy).
  - The sandbox depends on the target (see [per deployment target](#per-deployment-target)):
    none on macOS, best effort when the kernel lacks Landlock (`apply_or_warn`
    warns and runs), and inside a container it depends on the container's own
    seccomp profile allowing Landlock's syscalls.
  - Landlock limits TCP by port, not by host; UDP is not limited.
- **Evidence.** ambit's lockdown tests (locked children that try what they
  mustn't), `Seccomp: 2` in the server's `/proc` status in ambit's
  acceptance run, and `punk-server-http` SSRF/redirect/allow-list tests.

### T6. Compiler and ABI faults

A bug in the translator, in Roc, or in the ABI breaks a guarantee without the
app doing anything wrong: wrong code, a use-after-free, a value read with the
wrong layout.

- **Promise.** None beyond "we test it". This is the TCB.
- **How it is contained.** All raw memory access is in one crate
  (`platforms/roc-abi`), which mirrors Roc's `str.zig`/`list.zig` and asserts
  64-bit little-endian. A server checks that each request frees what it
  allocated (`thread_live_bytes`). Upstream Roc is merged only behind the
  golden tests and the server spec. The sandbox (T5) limits what a memory
  error could reach.
- **Not covered.** No fuzzing of the query compiler or the ABI yet (K1;
  the translator, formatter, `punk check --json` fixes and `json` package are
  fuzzed in CI via `test/fuzz.sh`). No differential tests against equivalent
  Roc programs yet.
- **Evidence.** Golden tests, translator unit tests, `test/fuzz.sh`
  (`src/punk/fuzz.zig` and `test/fuzz/fuzz_json.py`), the server spec with the
  leak check.

### T7. HTTP-level attacks

Request smuggling, header injection, response splitting.

- **Promise.** One request per connection and no chunked bodies, so there is
  nothing to desynchronize. The host checks every response: a status outside
  100-999, or a header name or value HTTP can't carry (a line break), turns
  the response into a 500, so request data can't inject a header.
- **Not covered.** The server speaks plain HTTP. TLS for clients has to be
  terminated in front of it (a load balancer, an ingress, a proxy). There is
  no HTTP/2. CORS, CSRF, cookies and content types are the app's job.
- **Evidence.** ambit's parser tests (`limits_and_rejections`). The
  response check in the host (`to_http` in `platforms/server/host/src/lib.rs`)
  has no test of its own yet.

### T8. The supply chain

A dependency, the compiler or the toolchain is replaced or changes under us.

- **What is pinned.**
  - Roc: a commit of eelcoh/roc and its Zig package hash (`build.zig.zon`).
  - ambit: a commit (`rev =` in each `Cargo.toml`).
  - Rust crates: `Cargo.lock`; the container build uses `--locked`.
  - The four crates patched for Hermit are vendored in the repository
    (`platforms/server/hermit/vendor`), with what changed listed.
  - punk packages: by URL with the BLAKE3 hash of the bundle in the URL; the
    download is checked against it.
  - punk itself: the `Dockerfile` written by `punk new` pins `PUNK_VERSION`
    and `PUNK_INSTALL_SHA256` (verifying `install.sh` by SHA-256 before
    running it, failing closed if unset), and `install.sh` checks the release
    archive against `SHA256SUMS`.
  - GitHub Actions in `punk.yml` and the checkout/setup steps of
    `release.yml`: by commit.
- **Not covered.**
  - `SHA256SUMS` comes from the same release as the archive: it catches a
    broken download, not a replaced release tag (though `install.sh` itself
    is pinned by SHA-256 in the `Dockerfile`).
  - Some actions are pinned by tag only: `upload-artifact`,
    `download-artifact` and `setup-node` in `release.yml`, and the actions in
    `docs.yml` and `editor.yml`. The release workflow builds what users
    install, so its actions should all be pinned by commit.
  - The punk hosts don't run ambit's dependency checks (`cargo ambit check`:
    the allow-list, cackle's per-crate permissions, the attack-surface
    report). ambit's apps have them; punk's server, Postgres and Mongo crates
    don't yet, so a new transitive dependency doesn't show up in review.
  - The roadmap's "Roc packages only from an approved list" isn't
    implemented: any package URL with a hash is accepted.
  - Base container images in the `Dockerfile` are pinned by tag rather than
    digest.
- **Evidence.** CI builds with `--locked`; the package hash check in the
  bundle loader.

## Per deployment target

The same app runs in three ways. What the platform around it adds:

| | native (Linux) | native (macOS) | container (`punk new` Dockerfile) | Hermit unikernel |
|---|---|---|---|---|
| Process sandbox | Landlock + seccomp (`Lockdown`), enforced on kernels with Landlock; otherwise a warning | none (`apply_or_warn` warns) | the image: distroless, no shell, non-root user; plus `Lockdown` inside when the container's seccomp profile allows Landlock | no syscalls in the usual sense: the app and the kernel are one image in one address space |
| What else is reachable | what the OS user can reach, minus the lock | what the OS user can reach | only what's in the image (the binary and CA certificates) | only what's compiled in: TCP and the network driver; no file system, no shell, no other programs |
| Isolation from the host | the kernel | the kernel | the kernel + namespaces | the VMM (QEMU, uhyve, Firecracker); QEMU is a lot of device-emulation code, so uhyve or Firecracker is part of the claim |
| Memory protection between app and kernel | yes | yes | yes | no: a memory error in the app can reach the unikernel's kernel (but not outside the VM) |
| Secrets | environment variables | environment variables | environment variables (`docker run -e`) | the kernel's command line (`env=NAME=value`), visible to whoever starts the VM |
| Database TLS | rustls, required for a database not on this machine; the certificate is always checked | same | same | same, but only roots from Mozilla's list (no `sslrootcert`: no files) |
| Entropy | OS | OS | OS | RDSEED; the image refuses to run without it |
| Mongo | yes | yes | yes | not yet |
| Restart after a crash | whatever runs it (systemd) | whatever runs it | the orchestrator | whatever starts the VM |

In short: on Linux, in a container and on Hermit, a compromised app is
contained to its grants. On macOS it isn't: that is a development target, not
a deployment one.

## Known gaps

Found while writing this document by trying to get around the rules. The
first three are issues on eelcoh/punk; the order is by impact.

### Gap 1. A small JSON body stops the server

Issue [#74](https://github.com/eelcoh/punk/issues/74). **Fixed**: nesting deeper than 128 levels is a parse error.

`Json.Value.parse` (and so `D.decodeString`) recurses once per level of
nesting without a limit. A worker thread of the server has a 256 KiB stack,
and about 400 levels overflow it. Reproduced: a 1,200-byte body of `[`s and
`]`s, posted to an endpoint that decodes JSON, ends the process with "thread
'http-2' has overflowed its stack" (exit 134). Every punk server that decodes
JSON from a request has this, the tutorial's notes API included.

Direction: a nesting limit in the parser (say 128, an error past it, like
most JSON libraries), and the same for anything else in the standard library
that recurses on input. Longer term: making a crash not take down the other
requests (T4).

### Gap 2. Raw SQL can change who the database thinks the user is

Issue [#75](https://github.com/eelcoh/punk/issues/75). **Fixed**: P303 rejects such SQL, and the Postgres host refuses it too (also when it comes from a Roc module, gap 3), with a test against a real database.

The policies read the user from the setting `punk.user_id`. The app's role
may set custom settings, and P303 doesn't look at what a statement does, so
this compiles:

```
Sql.query "SELECT set_config('punk.user_id', 'alice', false)" []
```

With `false` the setting is for the session, not the transaction. The
connection goes back to the pool, and every later query on it that runs
without `Db.runAs!` runs as alice, for any request. Reproduced against
Postgres 16 with the policies punk generates: a query as nobody sees 0 rows,
after the statement above it sees alice's rows, and still does after a
`Db.runAs!` transaction for bob ends.

This needs app code that does it, so it is about a careless or misled agent,
not a client. But row-level security is meant to hold whatever the app's
code does, and here it doesn't.

Direction: P303 rejects statements that change settings or roles (`SET`,
`RESET`, `set_config`, `SET ROLE`, `SET SESSION AUTHORIZATION`, and any
mention of `punk.`), and the pool resets the `punk.*` settings when a
connection comes back (or runs every query in a transaction that sets them
all, empty when there is no user), so one bad statement can't outlive its
request.

### Gap 3. Roc modules next to an app skip the punk rules

Issue [#76](https://github.com/eelcoh/punk/issues/76). **Fixed**, by the
first direction below: importing a `.roc` file next to the program is now an
error (P103); Roc code comes in as a package.

punk and Roc modules can import each other (README, "Roc compatibility"). A
`.roc` file next to the app is compiled with it but not checked by the punk
rules. Reproduced: an `Evil.roc` with

```roc
import pf.Sql

dynamic : Str -> Sql.Query
dynamic = |table| Sql.query([], Str.concat("DELETE FROM ", table))
```

imported from the app gives `punk check` "0 errors": SQL built from a string
(P301) and `crash` (P101) both pass. Row-level security still holds (gap 2
aside), but SQL injection is back.

Direction, a choice to make: either an app's own modules are `.punk` only
(Roc code comes in as packages, which can't import the platform), or the
punk rules learn to read the Roc modules of an app too.

### Gap 4. Integer overflow stops the server

**Fixed** by [ADR 0009](adr/0009-request-isolation.md): `+`, `-`, `*` still
trap on overflow, and a trap now ends only its request, with a 500. Part of
the numbers work in K1 (issues #45 and #53).

### Smaller ones

- Release workflow actions pinned by tag (T8).
- No `cargo ambit check` (dependency allow-list, cackle, attack-surface
  report) on punk's hosts (T8).
- No approved list of packages (T8).
- `Log` writes the app's text as it is: a line break in a value from the
  request starts what looks like a new log line. Not checked yet.

## How the claims are checked

- **The rules**: a golden test per rule and code (`test/golden/`), and from
  now on a bypass test per gap above that must fail to compile (or, for the
  runtime ones, must not stop the server).
- **Row-level security**: the Postgres tests in
  `platforms/server/postgres/src/tests.rs`, against a real database in CI.
- **The sandbox**: ambit's lockdown tests and acceptance runs.
- **Fuzzing**: `test/fuzz.sh` (`src/punk/fuzz.zig` for the translator,
  formatter and `punk check --json` fixes; `test/fuzz/fuzz_json.py` for the
  `json` package).
- **Simulations**: `expect!` tests and `Sim.together!` deterministic
  simulations on ambit's `sim` backend (K5).
- **Next** (roadmap K1): fuzzing the query compiler and the ABI, and property
  tests that generated SQL only ever has values as parameters.

When a claim in the README changes, this document changes in the same pull
request.
