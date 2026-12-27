# ADR 0009: One Bad Request Ends Only That Request

- **Status**: Accepted (decides the open part of [ADR 0001](0001-integer-overflow.md); addresses `docs/security.md` T4 and gap 4, issues [#45](https://github.com/eelcoh/punk/issues/45) and [#53](https://github.com/eelcoh/punk/issues/53))
- **Context**: Robust JSON API priority (roadmap, punk#19), security model T4 (availability)

## Context

A punk server is one process with a pool of ambit worker threads. Today, three
things a remote client can trigger stop that whole process, and with it every
request in flight on the other workers:

1. **Integer overflow** in `+`, `-`, `*`. Roc traps, the trap calls the host's
   `roc_crashed`, and `roc_crashed` aborts (`platforms/server/host/src/lib.rs`).
   `"9223372036854775807"` from a request plus one is enough.
2. **`crash`** and every other Roc runtime trap (P101 keeps `crash` out of app
   code, but the compiler, the builtins and packages can still trap).
3. **The `request-memory` limit** (`[limits]` in `punk.toml`, punk#105): when
   one request holds more Roc memory than the limit, `punk-roc-abi` calls
   `exit(1)`, because there is no other way out of Roc code today.

A fourth one, **stack overflow** from deep recursion on input-sized data, also
stops the process (SIGSEGV on the worker's guard page on Linux, a fault in
the unikernel on Hermit).

The root cause is the same for all of them: compiled Roc code can't be
unwound, so the host has no way to end one request and carry on. ADR 0001
listed ways to make *arithmetic* not trap, but it left the decision open and
it does nothing for 2, 3 and 4.

Constraints:

- It must work in a container on Linux **and** in the Hermit unikernel (no
  processes, no signals, one address space).
- ambit is a stable, deliberately versioned foundation that doesn't know punk.
  Its API should not change for this.
- The long-term plan (roadmap L, `stap10-na-roc.md`) replaces Roc by our own
  compiler that emits safe Rust. Whatever we choose should still mean the same
  thing then, and the Roc-specific part should be small and disappear with Roc.
- Correctness over never-crash (roadmap K1): a wrong number that looks right
  is worse than a request that fails.

## Options considered

### A. Saturating `+`, `-`, `*` through a seam in `eelcoh/roc`

ADR 0001's recommendation: change codegen on the `punkroc` branch so integer
`+`, `-`, `*` saturate instead of trapping.

- *Pros*: No overflow trap at all; keeps Elm syntax and polymorphism.
- *Cons*: Fixes only cause 1. Silently wrong results (`MAX + 1 == MAX`) that
  pass validation and get stored. A permanent change in Roc's codegen, which
  is exactly the kind of seam that makes upstream merges harder, and the
  meaning of `+` would have to be carried over into our own compiler later.

### B. Checked arithmetic plus a check rule

Require `Int.checkedAdd` and friends (they exist) for request-derived numbers,
enforced by a new rule.

- *Pros*: Overflow becomes visible in the types (`Result Int Overflow`). No
  Roc change.
- *Cons*: Fixes only cause 1. The translator runs before type checking and has
  no taint information, so the rule either forbids every `+` on integers
  (unusable for people and agents alike) or is easy to get around. Can be a
  later lint on top of D, not the safety net.

### C. Worker processes, restarted by the host

Run each worker as a separate process; when one dies, the supervisor starts a
new one and the other requests carry on.

- *Pros*: Covers 1-4, strong isolation (separate memory).
- *Cons*: **Does not exist on Hermit** (no processes), so the unikernel, our
  strategic target, keeps the current behaviour. Needs a supervisor, a
  connection hand-off and database pools per process, and would have to live
  in ambit (API change). In Hermit's model the closest thing is "the
  orchestrator restarts the VM", which is what we already have.

### D. A request boundary in the host (chosen)

The host runs the app's handler for one request inside a **crash boundary**.
A trap ends that request with `500 Internal Server Error`; the worker, the
process and every other request carry on. This is the same technique upstream
Roc itself uses to survive crashes while evaluating code at compile time
(`src/eval/crash_boundary.zig`, `src/sljmp/` in the compiler): save the
registers before calling into Roc, and on a crash jump back to that point.

How, concretely (all in `platforms/roc-abi` and `platforms/server/host`):

1. **Boundary.** A tiny assembly function `punk_try_call(buf, f, ctx)`
   (x86-64 and AArch64, about 20 instructions each) saves the callee-saved
   registers, the stack pointer and its return address, calls `f(ctx)`, and
   returns 0. `punk_escape(buf)` restores them and makes that call return 1.
   Because the boundary is a normal function call that returns an `int`, Rust
   never sees a function that "returns twice". It runs the same on Linux,
   macOS and Hermit: it needs no libc, no signals, no unwind tables.
2. **What is jumped over** is only Roc's own frames and two small host frames
   (`roc_crashed` / `roc_alloc` and the callback that calls `roc_handle`),
   which hold nothing that needs dropping when they jump. Hosted functions
   never jump: a trap only comes from Roc code, and each hosted function
   holds a guard for its whole body (a test checks that every one does).
3. **Memory.** Every Roc allocation made during a request is on a per-request
   list (the allocation header that held only the size now also holds the
   two ring pointers and the alignment). On a normal return the list must be
   empty (today's leak warning).
   After a jump, the host frees everything still on it. Nothing a request
   allocates can be reachable afterwards: Roc values are never shared across
   requests or threads (settings are decoded again per request), and literals
   are static data that is never freed.
4. **Causes 1 and 2.** `roc_crashed` logs the message and escapes to the
   boundary instead of aborting.
5. **Cause 3.** `request-memory` escapes too, when the allocation comes from
   Roc code. When a hosted function is building its result, the allocation
   goes ahead and the request is marked; the next allocation from Roc code
   escapes, or, if there is none, the request still answers 500.
6. **Database state** is already per request: an open Postgres or Mongo
   transaction is rolled back by `with_app` when the request ends, and that
   now also happens after a jump.
7. **Outside a request** (startup, settings check) a crash still stops the
   process: there is nothing sensible to answer.

Stack overflow (cause 4) is a follow-up, not part of the first step: on Linux
it needs an alternate signal stack and a SIGSEGV handler that escapes to the
same boundary (as upstream Roc does); on Hermit it needs a stack check in the
kernel. Until then it keeps stopping the process, as today.
See [ADR 0011](0011-linux-request-stack-overflow.md) for the proposed Linux
recovery and the Hermit kernel limitation.

- *Pros*: Covers 1, 2 and 3 with one mechanism, on Linux and Hermit alike. No
  change in Roc, in ambit, or in the meaning of the language. The
  Roc-specific part is small and lives in one crate. Keeps "overflow is an
  error" instead of a silently wrong number.
- *Cons*: Unsafe code in the trusted computing base (the jump and freeing
  memory behind Roc's back), so it needs thorough tests: overflow, `crash`,
  memory limit, nesting, many threads, and no leaks afterwards. Every
  allocation costs three more words and a list update. Trusts
  that Roc code keeps no state between calls (true today; checked by a test
  that runs a crashing request between normal ones).

## Decision

Adopt **D**: a trap in a request ends that request with 500, not the process.

This also settles the open part of ADR 0001: **`+`, `-`, `*` keep trapping on
overflow** (no saturating or wrapping default). A trap is a failed request,
like a panic in a Rust or Go handler. `Int.checked*` stays for code that wants
to handle overflow itself, and `Dec` for money. `x // 0 == 0` is unchanged
(later superseded on 2026-12-27: see [ADR 0001 amendment](0001-integer-overflow.md#amendment-2026-12-27-division-by-zero-and-min---1-trap-45-534), #534).

The contract the platform promises is: *a request that traps gets a 500 and
leaves nothing behind; other requests don't notice.* That contract outlives
Roc: in our own compiler (roadmap L) generated Rust panics on overflow and the
host catches it per request with `catch_unwind`; the assembly boundary and the
allocation list are then removed.

## Consequences

- `docs/security.md` T4 and gap 4 change from "stops the server" to "answers
  500"; `request-memory` becomes a per-request limit for real.
- The server log gets one error line per trapped request, with the trap's
  message (sanitised like other log lines).
- `punk-roc-abi` gains the boundary and the allocation list; the server host
  uses them in `Handler::handle`. CLI and TUI hosts keep stopping on a crash
  (one program, one user).
- Tests: a server test that sends an overflowing request, a `crash`, and a
  request over `request-memory` between normal requests, on many threads,
  checking the answers, that the process lives, and that no bytes leak; the
  same overflow request in the Hermit CI job.
- Follow-ups: stack overflow (Linux first), and maybe a lint that suggests
  `Int.checked*` where request data meets `+`.
