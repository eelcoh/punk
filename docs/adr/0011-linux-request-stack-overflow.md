# ADR 0011: Isolate Request Stack Overflow on Linux

- **Status**: Implemented (accepted 2026-12-06; implemented 2026-12-13)
- **Context**: [ADR 0009](0009-request-isolation.md), availability threat T4, [#157](https://github.com/eelcoh/punk/issues/157)

## Context

Deep recursion in an app can exhaust a worker's native stack. On Linux the
worker can fault on its guard page, where an ordinary signal handler may
have no space to run. The existing request boundary already knows how to
recover from a Roc trap, release the request's allocations, and let the
server roll back any open transaction.

## Options considered

- **Compiler-inserted stack checks** could report exhaustion through the
  existing trap path, including on Hermit. This needs coverage of every
  native code path that can grow the stack and a way to pass each worker's
  stack limit to generated code.
- **Linux guard-page recovery** can use the existing request boundary
  and a host-owned worker stack with a known guard range. Roc uses this
  technique in `src/base/signal_handler.zig`. It adds signal handling to
  the trusted host and depends on being able to identify the guard.

## Decision

Use Linux guard-page recovery for the native server. Keep the platform
code in the server host and its Roc ABI support. Use the existing
request boundary and keep ambit's public API.

1. Run Roc on a host-owned worker stack: at startup, in punk's wiring
   before `ambit_server_native::serve`, `punk_server::install_request_stacks`
   preallocates `listen.threads` page-aligned mappings with `mmap` (each a
   fixed 2 MiB usable stack plus a `PROT_NONE` lower guard of at least
   64 KiB) and as many alternate signal stacks (at least 64 KiB each). Do
   not infer the guard from pthread attributes. No new `punk.toml` key is
   introduced. Fail startup if provisioning or signal installation fails,
   and keep the mappings alive for the life of the process.
   On its first request, each worker thread claims one slot from the pool,
   calls `sigaltstack` on itself, and records the exact guard bounds in
   preinitialised ELF TLS (`.tbss`). If a worker cannot claim a slot or
   `sigaltstack` fails, that request returns 500, logs one error line, and
   Roc never runs unprotected.
   Ambit retains ownership of its worker threads. The `punk_try_call`
   assembly trampoline saves the original stack pointer, switches to the
   16-byte-aligned top of the owned mapping before entering Roc, and
   restores the original stack on normal return or escape. The live jump
   target resides on the original stack. No new worker threads or ambit API
   changes are required.
   Validate stack alignment, guard coverage and stack-probing assumptions;
   faults that bypass the guard are not recoverable.
2. Install a process-wide SIGSEGV handler with `SA_SIGINFO` and
   `SA_ONSTACK`. Recover only from a synchronous memory fault
   (`SEGV_MAPERR` / `SEGV_ACCERR`) in the current worker's guard range with
   a live escape target while recovery is armed, not disarmed by a host
   entry shim, and not interrupted inside a shim. A hosted function,
   runtime allocator/panic hook, startup, an unregistered thread, and any
   other fault take the fatal signal path. Preserve and chain to the
   previous signal disposition for faults the host does not handle.
3. Use one escape boundary: the live `punk_try_call` save point and
   `punk_escape` from ADR 0009 (no separate `sigsetjmp`/`siglongjmp`
   boundary). The escape may cross only Roc-generated frames and a minimal
   assembly entry trampoline; keep Rust ownership, locks and pending `Drop`
   outside the jump interval.
   Every host entry point callable from Roc (`roc_alloc`, `roc_dealloc`,
   `roc_realloc`, `roc_dbg`, `roc_expect_failed`, `roc_crashed`, and every
   `roc_*` hosted function) enters through a small assembly shim generated
   from one authoritative list (`punk_roc_abi::host_entry_shims!`). The
   shim increments the `.tbss` disarm counter before any stack access in
   host code, redirects return to `punk_shim_return`, and tail-jumps to the
   Rust implementation (`__punk_host_<symbol>`) without altering stack
   alignment or register/stack arguments. Recovery re-arms only after the
   Rust implementation has returned. An overflow in host code (including a
   function prologue or `roc_alloc`) is therefore fatal; an overflow in
   Roc's own frames (including Roc's `call` into a shim) escapes to a 500.
   `hosted()` remains the Rust-side guard for request-memory marking;
   callbacks invoked from inside a hosted function keep stack recovery
   disarmed.
4. Keep the handler path async-signal-safe. Read only preinitialised ELF
   TLS (`.tbss`), clear the recovery target and record the overflow flag
   without allocation, and restore the interrupted signal mask from
   `ucontext.uc_sigmask` before jumping to `punk_escape`. A subsequent
   overflow still reaches the handler on the reused alternate signal stack.
   Logging, allocation cleanup, and transaction rollback run after the
   jump on the normal host stack. The response is 500.

Hermit x86-64 kernel 0.13.2 handles page faults in its exception handler
and calls `scheduler::abort()`. Even if a guard catches the overflow,
that path cannot hand the interrupted request back to the Rust host.
Hermit keeps its current behavior until it has a kernel recovery
mechanism or native compiler stack checks. The intended long-term fix
is compiler-inserted stack checks in Punk Core / Rust backend (roadmap
goal L), with coverage of every stack-growing path.
[Hermit page-fault handler](https://github.com/hermit-os/kernel/blob/v0.13.2/src/arch/x86_64/mm/paging.rs)

## Consequences

- Test a real native server handler with non-tail recursion driven by
  request body length. On one worker, two deep requests each return 500
  and a following shallow request succeeds. Exercise the build used
  for Linux deployments and check normal allocation cleanup.
- Use subprocess tests for fatal SIGSEGV cases, including faults
  outside a request and faults outside the worker guard during a request.
  A subprocess that exhausts the stack inside a hosted function must
  terminate rather than recover. Test repeated recovery, signal mask and
  alternate-stack reuse, transaction rollback, and both libc targets.
  Verify the CI build passes before merging.
- Update security model T4 in this PR, distinguishing the proposed Linux
  recovery from verified behaviour. Hermit and faults outside the owned
  guard retain the process-wide exhaustion limitation.
