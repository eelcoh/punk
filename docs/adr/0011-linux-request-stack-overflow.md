# ADR 0011: Isolate Request Stack Overflow on Linux

- **Status**: Proposed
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
  and the worker stack already provisioned by pthreads. Roc uses this
  technique in `src/base/signal_handler.zig`. It adds signal handling to
  the trusted host and depends on being able to identify the guard.

## Decision

Use Linux guard-page recovery for the native server. Keep the platform
code in the server host and its Roc ABI support. Use the existing
request boundary and keep ambit's public API.

1. Establish the current worker's guard range before entering Roc and
   provide a thread-local alternate signal stack. Use verified Linux
   pthread stack bounds and guard semantics for both glibc and musl.
   If the guard or alternate stack is unavailable, the request has the
   existing fatal behavior on stack exhaustion. Preserve any alternate
   stack already installed for the thread if it can be used safely.
2. Install a process-wide SIGSEGV handler with `SA_SIGINFO` and
   `SA_ONSTACK`. Recover only from a synchronous memory fault in the
   current worker's guard range with a live escape target while Roc is
   executing. A hosted function, startup, an unregistered thread, and
   any other fault take the fatal signal path. Preserve the previous
   signal disposition for faults the host does not handle.
3. Keep the handler path async-signal-safe. Read only preinitialised
   thread state, clear the recovery target before escaping, record the
   cause without allocation, and restore the interrupted signal mask
   before the jump. A subsequent overflow must still reach the handler.
   Logging, allocation cleanup, and transaction rollback run after the
   jump on the normal stack. The response is 500.

Hermit x86-64 kernel 0.13.2 handles page faults in its exception handler
and calls `scheduler::abort()`. Even if a guard catches the overflow,
that path cannot hand the interrupted request back to the Rust host.
Hermit keeps its current behavior until it has a kernel recovery
mechanism or native compiler stack checks.
[Hermit page-fault handler](https://github.com/hermit-os/kernel/blob/v0.13.2/src/arch/x86_64/mm/paging.rs)

## Consequences

- Test a real native server handler with non-tail recursion driven by
  request body length. On one worker, two deep requests each return 500
  and a following shallow request succeeds. Exercise the build used
  for Linux deployments and check normal allocation cleanup.
- Use subprocess tests for fatal SIGSEGV cases, including faults
  outside a request and faults outside the worker guard during a request.
  Include a hosted call in coverage for the escape restriction.
- Update the security model when the Linux behavior ships. Hermit and
  Linux threads without an identifiable guard retain the stack
  exhaustion limitation.
