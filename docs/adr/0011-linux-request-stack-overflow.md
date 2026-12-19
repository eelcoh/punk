# ADR 0011: Isolate Request Stack Overflow on Linux

- **Status**: Accepted (2026-12-06)
- **Implemented**: in [#245](https://github.com/eelcoh/punk/pull/245) (2026-12-13)
- **Amended**: Hermit x86-64 (accepted 2026-12-16, [#214](https://github.com/eelcoh/punk/issues/214)), see [Amendment: Hermit x86-64](#amendment-hermit-x86-64)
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
   preinitialised ELF TLS (`.tbss`). A thread-local destructor clears the
   `.tbss` bounds, detaches `sigaltstack` (`SS_DISABLE`), and releases the
   slot back to the pool when a worker thread exits (so any future worker
   replacement reclaims the slot, in addition to `ambit-server-std`
   currently using a fixed non-respawning worker pool in
   `platforms/server/std/src/serve.rs`). If a worker cannot claim a slot or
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
   host code, redirects return to `punk_shim_return`, and tail-jumps to
   the Rust implementation (`__punk_host_<symbol>`) without altering stack
   alignment or register/stack arguments. Recovery re-arms only after the
   Rust implementation has returned. An overflow in host code (including a
   function prologue or `roc_alloc`) is therefore fatal; an overflow in
   Roc's own frames (including Roc's `call` into a shim) escapes to a 500.
   The per-thread shim return-address stack has a fixed nesting cap
   (`RET_STACK_CAP = 16`): in production server requests no hosted function
   or runtime hook calls back into Roc (and host allocations call
   `punk_roc_abi::allocate` directly rather than the shimmed `roc_alloc`
   symbol), so nesting depth is at most 1 in production and at most 2 in
   `Sim` tests (`roc_sim_request`); depth 16 is unreachable in practice and
   traps (`ud2`/`brk`) fail-closed if ever exceeded.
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
- **Return-address rewriting trade-offs**: replacing `[rsp]`/`x30` with
  `punk_shim_return` prevents debuggers and profilers from unwinding
  cleanly across shimmed host frames (there is no CFI for
  `punk_shim_return`) and is incompatible with x86 CET shadow stacks
  (`SHSTK`) if a binary is ever built or run with them enabled.
- **Stack probes and frame sizes**: Roc's LLVM backend does not emit stack
  probes (`probe-stack` / `__rust_probestack`); across 15 compiled test
  and example `libapp.a` archives (`test/server-abi` and `examples/*`),
  the largest x86-64 frame is 4,096 B (`Roundtrip.punk`; 2,536 B in
  `examples/library`), 16× smaller than the 64 KiB `PROT_NONE` guard. Any
  frame larger than the guard that skips it faults outside the guard and
  stays fatal by design.
- Update security model T4 in this PR, distinguishing the proposed Linux
  recovery from verified behaviour. Hermit and faults outside the owned
  guard retain the process-wide exhaustion limitation.

## Amendment: Hermit x86-64

- **Status**: Accepted (2026-12-16)
- **Implemented**: for #214 (vendored kernel patch, ambit-roc `roc/abi`,
  `test/hermit-stack.sh`). Verified on Firecracker v1.18.0 with
  hermit-loader v0.5.8 in
  [#267](https://github.com/eelcoh/punk/issues/267)
  ([run](https://github.com/eelcoh/punk/actions/runs/50038889649)): the same
  checks pass unchanged, with no change to the hook or the kernel patch.
  The `hermit-stack` guest of the microVM workflow repeats this weekly.
- **Context**: [#214](https://github.com/eelcoh/punk/issues/214),
  [ADR 0021](0021-keep-roc-as-backend.md) (Hermit stack overflow is a
  reopen criterion), [ADR 0020](0020-microvm-deployment.md) (Hermit on QEMU
  and Firecracker), [ADR 0023](0023-ambit-roc-platforms.md) (the request
  boundary lives in ambit-roc, `roc/abi`)

### Context

The decision above stops at Linux: on Hermit one deep recursion in a
request still stops the whole unikernel. With Roc kept as the long-term
backend this would be permanent, so ADR 0021 does not accept it. What we
know about Hermit 0.13.2 (the kernel every Hermit image builds, through
`hermit-rs` tag `hermit-0.13.2`):

- App code runs in ring 0 in one address space with the kernel. The
  `#PF` handler (`src/arch/x86_64/mm/paging.rs`) logs the fault and calls
  `scheduler::abort()`. There is no hook and no signal delivery.
- The `#PF` gate uses IST1 (`set_stack_index(0)` in
  `src/arch/x86_64/kernel/interrupts.rs`), and every task gets its own
  32 KiB IST1 (`TaskStacks::new` in `src/arch/x86_64/kernel/scheduler.rs`).
  So the handler still has a good stack when the task's stack is exhausted,
  on every core and for every worker at the same time.
- A task's stacks are laid out as unmapped page, IST1, unmapped page,
  kernel stack, unmapped page, user stack. Below the user stack sits **one**
  unmapped 4 KiB page and then the mapped kernel stack. Roc does not emit
  stack probes and its largest measured frame is 4,096 B (see above), so a
  frame can step over that page and write into the task's kernel stack
  without any fault.
- ambit's shared server loop (`platforms/server/std/src/serve.rs`) spawns
  workers with 256 KiB stacks. On Linux the request runs on punk's own
  2 MiB stack; running Roc on the Hermit worker stack would make the same
  request fail on Hermit that succeeds on Linux.
- `sys_mmap` with no protection reserves address space, but `sys_mprotect`
  always maps pages as present and its free list holds only 16 ranges.
  Hermit's own docs call these calls "not very POSIX-like yet". They are no
  base for a guard that must hold for the life of the process.
- The kernel is built from source by `hermit-rs`'s `build.rs`, from the
  `kernel` directory next to the `hermit` crate (1.9 MB of source).

### Options considered

- **A. Kernel fault hook plus guarded host stacks (chosen).** Patch the
  vendored kernel so a `#PF` can be handed to the host, which resumes the
  task at the request boundary. Reuses the Linux design: owned 2 MiB stacks
  with a 64 KiB guard, the `punk_try_call`/`punk_escape` boundary, the
  disarming host-entry shims and the `.tbss` state. Cost: a small patch to
  a vendored kernel that we keep in step with Hermit releases.
- **B. Compiler-inserted stack checks.** A prologue in every Roc function
  compares the stack pointer with a per-worker limit and calls the trap
  path. Portable (Hermit, macOS, AArch64) and needs no fault handling, but
  it is a code generation change in the Roc fork's LLVM backend (and its
  dev backend), which goes beyond the "upstream plus punk hooks" rule for
  `punkroc` and makes every upstream merge harder. Zig builtins that grow
  the stack need the same check, every function pays for a TLS load and a
  compare, and the check needs a reserve below the limit for the trap path
  itself. Kept as the fallback if A proves unworkable, and as the route if
  upstream Roc ever adds stack checks.
- **C. A recursion-depth counter inserted by the translator.** Roc code is
  pure, so a counter must be threaded through every function that can
  recurse, including recursion through lambdas passed to `List.walk` and
  friends, and mutual recursion across modules. It changes generated
  signatures and still guesses at stack use per level. Rejected.
- **D. Patch the IDT from the host at run time.** Possible in ring 0
  (`sidt`, then rewrite the `#PF` gate), but it depends on kernel internals
  without the kernel knowing, and breaks silently on any kernel change.
  Rejected.
- **E. Accept the limitation and rely on restarts or replicas.** The status
  quo. Rejected by ADR 0021.

### Decision

Use option A on Hermit x86-64. AArch64 Hermit is not deployed and keeps
the fatal behaviour.

1. **Vendor the kernel.** Vendor `hermit-rs` at `hermit-0.13.2` (the
   `hermit` crate plus its `kernel` directory) under
   `platforms/server/hermit/vendor/hermit-rs/` and point apps at it with a
   `[patch."https://github.com/hermit-os/hermit-rs.git"]` entry next to the
   existing `[patch.crates-io]` entries (`punk new server` writes both).
   `build.rs` then builds the patched kernel without an environment
   variable. The README table lists the patch as it does for the other
   vendored crates.
2. **Kernel patch (x86-64 only, two additions).**
   - `sys_alloc_guarded_stack(size, guard, &mut ptr)`: maps `size` bytes
     (writable, no-execute) with `guard` bytes of reserved, never-mapped
     address space directly below, and never hands that range out again.
     The pool lives for the life of the process, so there is no free call.
   - `sys_set_stack_fault_hook(hook)`, callable once: `page_fault_handler`
     first calls `hook(fault_address, error_code, &mut rip, &mut rsp)` when
     a hook is set. If the hook returns true, the handler writes the new
     `rip`/`rsp` into the interrupt frame and returns with `iretq`;
     otherwise it logs and aborts as today. The hook runs on the task's
     IST1 with interrupts off, so it must not take locks, allocate or log.
     It reads only memory that is always mapped (the per-task `.tbss`
     bounds and the stack pool table): a second `#PF` inside the hook would
     restart at the top of the same IST1 and overwrite the outer frame.
   - The default (non-`common-os`) handler takes the interrupt frame by
     value. The patch takes it as `mut stack_frame` and writes through
     `as_mut().update(...)`, as the `common-os` variant already does, and
     consults the hook only when `cs` is the kernel code selector.
   Nothing else in the kernel changes: no new task state, no scheduler
   change. Both additions are generic enough to offer upstream to Hermit
   later (Eelco decides).
3. **Host (ambit-roc `roc/abi`).** A Hermit variant of the stack module
   keeps the Linux pool, `.tbss` bounds, disarm counter, shim ranges and
   `punk_try_call` stack switch, and replaces `mmap`/`mprotect` with
   `sys_alloc_guarded_stack` (2 MiB stack, 64 KiB guard, one slot per
   `listen.threads`) and `sigaltstack`/`sigaction` with one
   `sys_set_stack_fault_hook` at startup. Startup fails if either call
   fails. ambit core (`ambit-server-hermit`, `ambit-server-std`) does not
   change.
4. **When the hook recovers.** Under the same rules as the Linux handler:
   a not-present fault (`error_code` without `PROTECTION_VIOLATION`) whose
   address lies in the current worker's guard, while recovery is armed,
   the disarm counter is zero and the interrupted `rip` is not inside a
   shim. Anything else returns false and the kernel aborts as today. On
   recovery the hook clears the armed flag, records the overflow, sets
   `rsp` to the original worker stack saved by `punk_try_call` (aligned as
   for a call) and `rip` to a small assembly stub that calls `punk_escape`
   with the saved registers. `iretq` restores the interrupted `RFLAGS`, so
   interrupts are back on before any host code runs. Logging, freeing the
   request's allocations and the transaction rollback then run on the
   normal worker stack, and the response is 500, as on Linux.
5. **Escape interval.** Unchanged from the Linux decision: the jump crosses
   only Roc frames and the entry trampoline; an overflow in host code or in
   a shim stays fatal.

### Consequences

- The Hermit CI job boots a server with the ADR 0011 handler (`/recurse`,
  recursion driven by body length, as in `test/server-abi/Roundtrip.punk`)
  on one worker: two deep requests each answer 500 and a following shallow
  request succeeds. A deep request inside a transaction rolls back. A fault
  outside the guard and an overflow inside a hosted function still stop
  the VM (checked by the boot log), so the fatal paths stay covered. A
  fault in host code with recovery disarmed must abort cleanly, not
  triple-fault.
- The implementation PR confirms that the patched kernel boots with
  hermit-loader v0.5.8, the loader ADR 0020's Firecracker path needs.
- The same image runs on QEMU and Firecracker, so both deploy paths of
  ADR 0020 are covered by one kernel patch; the Firecracker job reuses the
  test where it already boots the shortener.
- punk now carries a kernel patch. Each Hermit upgrade re-applies it, and
  the vendored tree grows the repository by about 2 MB. The kernel's own
  crate dependencies are still fetched by Cargo; offline builds (#235)
  have to include them.
- Request stacks on Hermit take 2 MiB of RAM per worker (8 MiB for the
  default 4 workers), on top of ambit's 256 KiB worker stacks. Hermit maps
  them eagerly, so this is committed RAM; the deploy docs mention it next
  to ADR 0020's ~40 MiB Firecracker footprint.
- Frames larger than 64 KiB that skip the guard still corrupt memory or
  stay fatal, as on Linux.
- The kernel's per-task user-stack guard stays one page. Code that runs on
  the worker stack (host code, Rust std) is not changed by this decision;
  widening that guard is a separate upstream question.
- `docs/security.md` (T4) and ADR 0021's reopen criterion are updated when
  the implementation lands, not before.
- If the kernel patch proves unworkable in the implementation (for example
  the `iretq` path into the stub fails on Firecracker), stop and come back
  with option B as an amendment, rather than shipping a partial fix.
