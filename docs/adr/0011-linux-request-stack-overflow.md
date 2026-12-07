# ADR 0011: Isolate Request Stack Overflow on Linux

- **Status**: Accepted (2026-12-06)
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

1. Run Roc on a host-owned worker stack: allocate a page-aligned mapping
   with `mmap`, protect the lower guard with `PROT_NONE`, and record its
   exact bounds before entering Roc. Do not infer the guard from pthread
   attributes. Use a fixed 2 MiB usable stack per worker,
   excluding guard and alternate signal stack; validate this budget on
   glibc and musl. No new `punk.toml` key is introduced.
   Fail startup if required stack provisioning fails. Keep mappings alive until execution has left them. Provide a
   separate thread-local alternate signal stack of sufficient size.
   Ambit retains ownership of its worker threads. The `punk_try_call`
   assembly trampoline saves the original stack pointer, switches to the
   aligned top of the owned mapping before entering Roc, and restores
   the original stack on normal return or escape. The live jump target
   resides on the original stack. No new worker threads or ambit API
   changes are required.
   Validate stack alignment, guard coverage and stack-probing assumptions;
   faults that bypass the guard are not recoverable.
2. Install a process-wide SIGSEGV handler with `SA_SIGINFO` and
   `SA_ONSTACK`. Recover only from a synchronous memory fault in the
   current worker's guard range with a live escape target while Roc is
   executing. A hosted function, startup, an unregistered thread, and
   any other fault take the fatal signal path. Preserve the previous
   signal disposition for faults the host does not handle.
3. The escape may cross only Roc-generated frames and a minimal C/assembly
   entry trampoline. Use the live `punk_try_call` save point and
   `punk_escape` from ADR 0009. Keep Rust ownership, locks and pending
   `Drop` outside the jump interval.
   Disable recovery before entering any hosted function and restore it
   only after normal return. A hosted-call overflow must be fatal.
   Audit the complete call path, including callbacks; a test alone does
   not prove the absence of undefined behaviour.
4. Keep the handler path async-signal-safe. Read only preinitialised
   thread state, clear the recovery target before escaping, record the
   cause without allocation, and restore the interrupted signal mask
   before the jump. A subsequent overflow must still reach the handler.
   Logging, allocation cleanup, and transaction rollback run after the
   jump on the normal stack. The response is 500.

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
