# ADR 0034: punk-lang, an Independent Language with a Replaceable Backend

- **Status**: Accepted (2026-12-27)
- **Context**: [#510](https://github.com/eelcoh/punk/issues/510), horizon 2 direction (2026-12-26), general-purpose goal [#520](https://github.com/eelcoh/punk/issues/520), [Eelco's request for a fuller comparison](https://github.com/eelcoh/punk/pull/527#pullrequestreview-6521760442) (2026-12-27)
- **Related**: [ADR 0021](0021-keep-roc-as-backend.md) (retain Roc and earn each step out of shadow), [ADR 0029](0029-project-model-and-name-resolution.md) (resolved names), [ADR 0024](0024-query-ir-rendered-by-platform.md) (query IR), [ADR 0028](0028-tui-host-commands-and-jobs.md) (host boundary)

## Summary

punk owns its language, packages, rules and diagnostics.
Choose criteria and triggers now; choose the backend later in #50 using evidence from two backends.
The main costs below are estimates, not comparative benchmark results.

- **N1, Roc:** ongoing compiler integration and Roc ABI risk.
- **N2, Rust:** build an emitter/runtime and pay rustc's build cost.
- **N3, own codegen:** own lowering, memory management and the largest maintenance burden.
- **Zig/C:** own the runtime and prove generated lifetime and arithmetic safety.
- **AOT Wasm:** add an engine, a guest/host boundary and unproven Hermit integration.
- **Trigger:** three months without relevant maintenance progress starts an exit evaluation.
- **Trigger:** a production blocker without a fix or safe workaround for four weeks escalates it.
- **Trigger:** an unabsorbable target/security break, or two syncs each over one maintainer-day, reopens retention immediately.

Keep strict evaluation with explicit laziness and reference counting, with no tracing GC by default.
Promise memory-safe programs given a correct compiler/runtime, and defined failures with the documented platform limits.
This decision changes no checker authority or numeric semantics; later stages need their own acceptance.

## Context

punk-lang owns its parser, project model, name resolution, rules, query IR
and platforms with Rust hosts on ambit. Its type checker runs in shadow;
Roc remains the final type checker and compiler backend. Owning the language
means owning its public contract, not necessarily every compiler stage.

Servers, TUIs, CLIs and browser apps are today's starting point. The broader
goal is a general-purpose language: application logic should be expressible
in punk and reusable across entry points. Crossload exposed gaps collected
in #520; it is a test case, not the language's scope. Pure domain logic and
orchestration belong in punk where practical. Hosts retain resource
ownership, OS/device access, native library bindings and the trusted runtime.
Files, processes, networking and concurrency cross explicit capabilities;
this ambition grants neither ambient I/O nor unrestricted FFI. Typed TUI host
commands remain the existing extension path (ADR 0028). Missing capabilities
and shared entry points need their own designs under #520.

### How this relates to earlier decisions

| Date | Direction | What this proposal does with it |
| --- | --- | --- |
| 2026-11-24 | N2: own frontend and typed IR (Punk Core), emitting Rust; N1/Roc a stopover, N3/own codegen a reserve. | Retains the analysis as a serious candidate, including the single-Cargo-build advantage; does not silently discard it. |
| 2026-12-11 | ADR 0021 explicitly superseded that destination, retained Roc and parked L2–L6. | Retains the decision against an immediate rewrite and the checker amendment's gates. |
| 2026-12-26 | #510 reframed the destination as an owned language with backend choice later. | Explicitly reopens the eventual choice for evaluation under #50; does not reinstate N2 or select N1 permanently. |

The November path had six stages: specification/typed IR; a Rust frontend
with byte-identical output; checker in shadow; checker leading; Rust backend
alongside Roc in CI; Roc removed. The current Zig frontend and shadow checker
show that those stages need not all be taken in that order. Rewriting the
frontend into Rust is a separate cost, not a prerequisite for generating Rust.
The historical note is summarized in ADR 0021 and Eelco's review above; it
is not present as a source file in this checkout.

We choose **criteria and triggers now, backend selection in #50**. We lack a
second working backend and comparable measurements to justify either N2's
performance/footprint or N1's long-term maintenance advantage. That is the
evidence gap reopening the choice, not proof the old analysis was wrong.

### Evidence and source dates

This analysis was checked on **2026-12-27**, against punk `6f82ed3`.
**Observed** means source inspection, existing test/CI evidence or an issue's
recorded reproduction; it does not mean a new benchmark. **Upstream** means
an external project's documented property. **Estimate** means an engineering
hypothesis for punk, including all relative effort and performance rankings
below. No competing backend was implemented or benchmarked for this ADR.
The [sources](#sources) give publication dates where available and a common
access date. Upstream claims about speed are not punk measurements.

## Analysis of alternatives

### Common language and runtime contract

**Evaluation.** Keep strict evaluation: values needed by a call are evaluated
before the call. Laziness is explicit, through functions/thunks such as
`Decode.lazy`; it is not transparent call-by-need. Ordinary lists are finite;
an unbounded producer needs explicit incremental state/functions, not an
implicitly lazy infinite list. This follows punk's existing decoder examples
in the [reference](../../src/punk/llms.txt) and Roc's documented strictness
[U1]. Strictness avoids hidden forcing points but does not guarantee bounded
work, allocations, recursion or execution time. All alternatives must keep
this behaviour; emitting Rust, Zig, C or Wasm does not choose evaluation
semantics for us.

**Memory management.** Preserve immutable application values. Roc documents
reference counting and mutation when uniquely owned, with copying when
shared, rather than a tracing collector [U1]. Its language prevents reference
cycles [U1]. For punk's strict immutable data, keep the same acyclic heap
invariant across closures, host handles and any future explicit laziness;
strictness alone does not prove that an arbitrary runtime cannot form cycles.
Reference counting is sufficient under that invariant. The Perceus research
supports reuse analysis, but results in Koka do not prove the correctness or
speed of Roc's implementation [U2].

Rust `Rc`/`Arc` with `make_mut` offers a candidate copy-when-shared runtime
[U3], [U4]. The emitter still must implement punk's values, closure captures,
sharing and update operations correctly. `Rc` stays within a thread; `Arc`
adds atomic count costs and is not by itself permission to share mutable
state [U4]. Rust permits reference cycles and leaks [U5]; the generated
representation must not introduce them. A custom RC runtime for N3/Zig/C
would need its own ownership/reuse analysis and validation.

A tracing collector is another possible implementation, not selected here.
It would require a collector, roots and possibly barriers/safepoints; LLVM
supplies integration mechanisms, not a collector [U6]. **Estimate:** heap
headroom, collection work and pause behaviour could conflict with small
Hermit images and request latency; a concurrent collector also needs target
thread support. These are measurements, not a blanket claim that all tracing
GCs pause globally. No backend-independent promise of "no GC pauses" or
hard real-time latency is made: RC destruction can also cause long chains of
work, and allocators/hosts can block.

The request allocation tracking in [ADR 0009](0009-request-isolation.md)
reclaims abandoned allocations after a trap; it is not a tracing GC or a
universal arena memory model. **Estimate:** an arena per request could simplify
bulk cleanup, but retains dead allocations until request end and cannot own
long-lived TUI models, closures or cross-request state without a separate
lifetime policy. It must not replace RC throughout the language by accident.

**Memory safety and the trusted base.** The public aim is memory-safe punk
programs, conditional on the compiler/runtime/hosts being correct. Today the
trusted base includes Roc codegen, Zig builtins, the Roc C ABI and layouts,
assembly recovery and host `unsafe`; [security.md](../security.md#the-trusted-computing-base)
lists those dependencies. A type-correct app cannot repair a codegen bug.
Safe generated Rust would move more ownership checks to rustc [U7], but the
emitter can still generate the wrong program; runtime internals, FFI and host
`unsafe` remain trusted. Zig's checks are not a borrow checker, and C/Zig
manual memory management leaves lifetime correctness to our emitter/runtime
[U8]. Wasm adds a guest isolation boundary [U9], not a proof of source
semantics or safe host imports. Isolation remains valuable even when guest
codegen is wrong.

**Failures and numeric semantics.** Preserve defined failures and per-request
cleanup/rollback, rather than allowing backend undefined behaviour to become
language semantics. Today `+`, `-`, `*` overflow traps; server request traps
answer 500. Linux guarded worker stacks and the Hermit x86-64 kernel patch
recover eligible stack overflow; macOS stack overflow, host faults and
startup traps have wider failure scope. See [ADR 0011](0011-linux-request-stack-overflow.md)
and [security T4](../security.md#t4-exhaustion-and-crashes-availability).
Current division/remainder-by-zero return 0 and signed-minimum division has
special behaviour documented there. The strict arithmetic direction in
[#45](https://github.com/eelcoh/punk/issues/45#issuecomment-8116478779)
and #511 proposes stronger traps; it is not implemented or decided by this
ADR. A backend comparison must distinguish current compatibility from later
accepted arithmetic changes, including in optimized builds.

Rust `catch_unwind` only catches unwinding panics [U10]; it is not a solution
to aborts, OOM or stack overflow on every target. N2 needs an explicit
failure representation/recovery design that works on Hermit and Wasm too.
N3/Zig/C need equivalent checked operations and recovery paths. Wasm traps
can end an instance call, but the host must still reclaim guest state and
roll back effects. None may use longjmp across live Rust destructors.

**Concurrency, determinism and developer experience.** Effects and scheduling
belong to hosts/capabilities; no new shared mutable app state or concurrency
primitive is approved. Preserve request isolation and deterministic
simulation inputs. Pure results must not depend on map traversal, module
order or reference counts. This does not promise deterministic wall-clock
scheduling or bit-identical binaries today. Pinned dependencies, toolchains,
flags, source paths and deterministic emission must be tested separately for
reproducible builds. The agent loop needs fast diagnostics and warm rebuilds;
optimized release time, binary/image size, source locations, stack traces
and debug information are separate evaluation axes, not secondary concerns.

### N1 — keep Roc, eventually behind punk's typed IR

**Observed:** this works today for native apps, browser Wasm and Hermit via
the existing host/build glue and tests. The toolchain includes our Zig
frontend, Roc's Zig compiler/builtins, LLVM and Rust/Cargo hosts; generated
Roc remains an internal intermediate language. The seam imports Roc's
internal compiler APIs, the stdlib bridge uses its builtins, and hosts use
`RocStr`/`RocList` layouts and a C ABI. An owned typed IR would reduce frontend
coupling but not remove those ABI/runtime dependencies.

**Upstream:** Roc's first numbered release, 0.1.0, was announced 2026-11-30
after the Rust-to-Zig rewrite; it remains pre-1.0 [U11]. That is more current
than calling it an unreleased rewrite. The announcement and July rewrite
account show recent development, not a guarantee of continued support [U11], [U12]. The foundation lists Richard Feldman, Folkert de Vries and Anton Van
Moere as its board [U13]; a board list is not a count of available compiler
maintainers. The rewrite account describes donations paying contributors
[U12]. These sources give no guaranteed staffing, maintenance SLA or funding
runway; we have not audited those. The release account names several
contributors, so "one maintainer" would also be an unsupported claim.

**Estimate:** lowest immediate migration effort; we continue building punk
features and an IR adapter rather than replacing monomorphization, RC,
closures and builtins. Unique-value reuse may outperform a simple Rust
runtime. Conversely, internal API churn, blocked pins and codegen defects
can dominate maintenance. Fast upstream builds and small native output are
not measurements for punk; frontend checking, compile-time evaluation,
LLVM optimization and host linking all need timing. The trusted base and
`roc-abi` remain. Failure to evolve upstream shifts that compiler burden to us.

### N2 — owned frontend/typed IR emitting Rust

**Proposed design:** emit a Rust module/crate built with the ambit host in
one Cargo build. Initially the frontend can stay Zig, so the toolchain is
Zig plus Rust/rustc and its codegen toolchain; only a separate frontend port
could remove Zig. Roc and the app/host `roc-abi` boundary disappear after
migration, not during the two-backend phase. App and host share Rust types
within one build; Rust's internal ABI is not a stable separately distributed
plugin ABI [U27]. Any prebuilt boundary needs its own versioning design.

Rust monomorphizes generic code [U14] and offers `Rc`/`Arc` copy-on-write
[U3], [U4]. We still build a small punk runtime crate: values and numeric
operations, collections/strings, closure/currying representation, builtin
semantics, capabilities and failure/resource accounting. Safe generated
code can reduce layout/refcount hazards, but cannot eliminate runtime/host
`unsafe` or semantic emitter bugs. Typed IR still needs a design for type
features that cannot be translated directly to Rust generics.

Rust has a stable release policy [U15]; the repo pins **1.97.1**, while the
live upstream library pages consulted show **1.101.0**. #50 must test the
pinned version rather than assume every documented newer feature exists.
Rust's Hermit target is **Tier 3**, cross-built with kernel integration and
`build-std`/equivalent steps, not an ordinary precompiled std target [U16].
The browser's `wasm32-unknown-unknown` is Tier 2 but lacks ordinary OS/thread
services [U17]. Both are viable evaluation targets, not proof this generated
runtime works on them.

**Estimate:** substantial emitter/runtime and host migration effort, less
compiler machinery than N3. rustc monomorphization/optimization can enlarge
build time and code size; Cargo caching could improve warm rebuilds but must
be measured. `make_mut` can reuse unique values, but naive cloning, atomic
counts or different lifetime choices may be slower/larger than Roc's RC
optimizations. There is no measured winner in throughput, latency, heap or
artifact size. This is the strongest candidate for reducing our handwritten
memory-management base, not an already demonstrated replacement.

### N3 — owned lowering/runtime with Cranelift or LLVM codegen

This means owning language lowering and runtime, not writing machine
instruction selection from scratch. **Upstream:** Cranelift is a Rust
codegen library for native ISAs, used in Wasmtime, and prioritizes compilation
speed over aggressive optimization [U18]. Its current crate is **0.139.1**,
still a pre-1.0 library API [U19]. LLVM offers a broader optimizer/codegen
infrastructure [U20]; its C API stability is best-effort, and textual IR
compatibility is not promised [U30]. Neither supplies punk's language runtime
[U6].

**Proposed design/estimate:** retain the Zig frontend and Rust hosts, add a
Rust Cranelift adapter or LLVM integration (C/C++ API/toolchain). We must own
specialization/monomorphization, closure conversion, layouts, RC/reuse,
builtins, checks, debug mapping and target object/linking glue. A versioned
C-compatible host boundary or another explicitly designed ABI remains;
removing Roc does not automatically remove FFI. New unsafe runtime and
lowering code enlarge our trusted base and review obligations.

Cranelift generating native instructions is not a Wasm-output backend [U18].
Browser support needs a separate Wasm emitter; the LLVM toolchain has a
Wasm object/linking path [U28], but punk must integrate it. Hermit needs ABI,
stack/failure and linker validation even if the ISA is supported. **Estimate:** highest ownership and migration cost;
Cranelift may shorten development codegen, LLVM may improve optimized
runtime speed. Neither establishes total compile time once type checking,
compile-time work and linking are included. Native artifacts can avoid an
embedded engine, but their size and runtime allocation behaviour depend on
our runtime. We exchange upstream Roc risk for our own compiler maintenance
plus a still-versioned codegen dependency.

### Emit Zig or C

**Proposed design/estimate:** Zig emission keeps the current frontend
implementation language, but Rust/Cargo remains for ambit hosts. C emission
adds C source and a C compiler (possibly Zig's driver); neither produces the
single Rust type boundary of N2. Both need owned specialization, closures,
value layouts, RC, builtins and explicit failure/overflow operations. The
app/host C ABI persists with our own layouts. Generated lifetime, bounds and
aliasing mistakes can become memory errors; runtime checks do not replace
Rust's safe ownership checks [U7], [U8]. C emission must also avoid undefined
behaviour in generated arithmetic and pointer operations [U29].

**Upstream/observed:** Zig **0.17.1** is pre-1.0, released 2026-11-02 [U21],
and is already the repo's minimum frontend compiler version. Removing Roc
without removing Zig does not remove pre-1.0 toolchain risk. Zig exposes
manual allocation; ReleaseFast/ReleaseSmall disable safety checks by default
[U8]. Emission must implement punk checks explicitly in every build mode.

**Estimate:** smaller conceptual jump than own machine-code lowering, but
more memory-management responsibility than safe Rust emission. C offers a
widely supported interchange layer, Zig more compile-time tooling; both
still need optimized-build and debug/source-map evaluation. Backend compile
time and output size have no punk measurements. Wasm output needs a working
allocator and browser imports. Hermit is not proven by a freestanding target:
Rust's target guide explicitly warns about mixing C and Rust [U16]. Our
existing foreign Roc object integration is evidence a custom route can work,
not that generated Zig/C has a supported turnkey route. A prototype must
prove linking, allocation, crash recovery and kernel compatibility.

### Wasm, AOT-compiled inside the native host

This changes isolation and delivery, not just syntax emission. **Proposed
design:** emit Wasm (initially possibly using Roc), precompile it, then load
it in a Rust host engine such as Wasmtime. Keeping Roc to produce Wasm does
not resolve a stalled Roc compiler. An owned Wasm emitter would need N3-like
lowering/runtime work; lowering from Rust has N2-like work. The toolchain
adds the engine/AOT compiler, guest/host imports, memory marshalling and
resource/instance accounting. These replace the Roc value ABI, not all ABIs.

**Upstream:** Wasmtime documents sandboxing and explicit host imports [U9],
AOT precompilation [U22], and a Rust runtime with unsafe internals [U23].
AOT removes runtime compilation, not the execution engine or security updates.
Its platform guide still requires executable-memory support and does not
promise static linking of one precompiled module [U24]; Hermit integration
is therefore unproven here. Browser delivery can use raw Wasm with browser
imports rather than a native AOT artifact. Wasmtime's versioned release/LTS
policy provides security maintenance windows, with API upgrade costs [U25].

**Estimate:** stronger containment of app memory errors than an in-process
native C ABI, while host import bugs remain trusted. The engine can dominate
a tiny app's artifact, but "always larger than the app" is not established:
Wasmtime documents size-oriented configurations, and its small interpreter
examples do not measure our AOT configuration [U26]. Measure stripped engine,
AOT guest, image, RSS, instantiation and cross-boundary copies together.
Bounds checks/calls may cost throughput; AOT can offset startup compilation.
No punk comparison establishes the net cost. A deployment that cannot meet
Hermit, footprint or native-AOT constraints is not an acceptable replacement.

### Comparison summary

All rows inherit the same language contract. **O** = observed current punk
integration; **E** = estimate/proposed work, not a benchmark result. Upstream
facts and qualifications are sourced in the sections above.

| Option | Toolchain and work beyond the checker | App/host boundary and added trusted code | Hermit / browser | Cost and performance hypothesis |
| --- | --- | --- | --- | --- |
| N1 Roc | O: Zig, Roc, LLVM, Rust; E: typed-IR adapter, ongoing seam maintenance. | O: Roc C ABI/layouts; compiler, builtins and ABI remain trusted. | O: current custom Hermit integration and browser Wasm tested. | E: least migration, continuing churn; RC reuse promising, total build/runtime/footprint need baseline. |
| N2 Rust | E: Zig frontend initially, rustc/Cargo; runtime, emitter, host conversion. | E: one-build Rust types replace roc-abi; smaller handwritten lifetime base, emitter/host still trusted. | E: Tier 3 Hermit and Tier 2 Wasm targets need runtime proof. | E: substantial work; rustc/code size and naive RC may cost, warm Cargo reuse may help. |
| N3 own codegen | E: Zig + Cranelift/Rust or LLVM/C++ integration + Rust host; full lowering/runtime. | E: own ABI, unsafe runtime/layout/refcount and codegen integration. | E: Hermit validation; separate Wasm emitter with Cranelift. | E: greatest maintenance; fast dev codegen possible, optimizer/size trade-offs unmeasured. |
| Zig / C | E: Zig or C compiler + Rust host; specialization, runtime and emitter. | E: C ABI with own layouts; manual lifetime/bounds/UB obligations. | E: custom Hermit linkage; Wasm allocator/imports. | E: medium/high ownership; no compile/runtime/size result; Zig adds no new language but remains pre-1.0. |
| AOT Wasm | E: guest compiler + AOT engine + Rust host; imports, marshalling, resource control. | E: sandbox ABI; engine and imports trusted, guest memory isolated. | E: Hermit engine/exec-memory proof; raw Wasm for browser. | E: potentially large engine overhead, startup benefit and boundary costs to measure; another update lifecycle. |

## If upstream Roc stops progressing

### What we actually depend on

**Observed in this repo:** generated Roc syntax (`translate.zig` and other
emitters); builtin signatures/semantics installed by `build.zig` and used by
the bridge; internal Zig modules such as `ctx`/`compile` imported by
`src/punk/roc/vfs.zig`; `RocStr`/`RocList` layout/refcounts in host code; and
Roc's LLVM code-generation path in the current compiler stack. The compiler
is pinned to fork commit `3971e694d28bbead6e04dbc35264124155a1dd76` in
[build.zig.zon](../../build.zig.zon). A pin preserves known behaviour, not
continued OS/toolchain compatibility, bug fixes or security maintenance.

Existing evidence is concrete but does not estimate an average maintenance
cost or predict abandonment:

| Repo record (checked 2026-12-27) | What it establishes / limitation |
| --- | --- |
| [#288](https://github.com/eelcoh/punk/issues/288), [#258 bisect](https://github.com/eelcoh/punk/issues/258#issuecomment-7862893721), [#271](https://github.com/eelcoh/punk/pull/271) | notes-users hit an ARC panic at `f93e85c6`; adjacent `51170124` built. Bisect and older pin were needed; this is one regression, not a general failure rate. |
| [#258/#271](https://github.com/eelcoh/punk/pull/271) | The same sync required app shadowing fixes and diagnostic/API adaptation. Pinning did not remove language churn. |
| [#439](https://github.com/eelcoh/punk/issues/439#issuecomment-8064606647) | Boxy lowering crashes on nested polymorphic captures; Eelco chose on 2026-12-25 to wait upstream and keep the fork close, using a decoder workaround. A narrow workaround is not a general fix. |
| [#338](https://github.com/eelcoh/punk/issues/338) | Recorded corruption/double-free during nested record updates and a flattening workaround. It demonstrates a memory-safety symptom, not a proven attribution of the defect to a particular compiler/runtime component. |
| [ADR 0009](0009-request-isolation.md), [#207](https://github.com/eelcoh/punk/issues/207), [#5](https://github.com/eelcoh/punk/issues/5) | Overflow required host containment; text ordering and recursive equality required language/translation work. These are costs and semantic mismatches, not evidence that every one is still unresolved. |

**Response to a stall:** keep the last validated pin while it remains safe
and usable. punk maintainers own triage for punk users; they cannot promise
an upstream fix or treat no upstream response as resolution. Reduce a repro,
try a punk-level workaround with conformance coverage, then propose either a
reviewed fork patch or migration work. #439's no-patch decision still holds
until Eelco changes it. Agents do not act on `roc-lang/roc`.

**Estimate:** maintaining a fork means understanding and testing RC,
specialization, compile-time evaluation, builtins, platform layouts and target
codegen, not merely updating hooks. Someone must also track LLVM/toolchain,
OS and security changes, backport fixes, reproduce builds and own advisories.
Source availability does not supply that staffing. N2/N3 also keep their
rustc/LLVM or Cranelift security dependencies; moving does not eliminate
compiler supply-chain risk. No person-month estimate is defensible without
an assigned maintainer and a patch trial; #50 must price that against an exit.

### Observable triggers and the cheapest next step

These are proposed policy thresholds, not measured reliability predictions.
Review these indicators monthly and at each blocked sync. On each event,
record dates, repro/impact and available workarounds in #50.
They start evaluation and an explicit decision, not an automatic production
switch or authority for the shadow checker.

| Trigger | Required action |
| --- | --- |
| No relevant compiler maintenance progress for **3 months**, evidenced by dated release/development reports and unanswered reproducible blockers | Start/refresh #50's dependency inventory and a minimal typed-IR-to-Rust vertical slice; ask Eelco who owns fork maintenance. Raw commit count alone is insufficient. |
| A punk production-blocking compiler bug has no accepted fix or safe workaround for **4 weeks** after a reduced repro is recorded | Compare a bounded fork repair with the smallest second-backend prototype covering the repro. Escalate immediately for suspected security impact; do not wait four weeks to contain it. |
| A required target, internal API or ABI changes beyond what the seam can safely absorb; a needed security fix cannot be backported; or upstream integration costs over **one maintainer-day in each of two consecutive syncs** | Reopen the retention decision immediately with logs and cost records, preserving ADR 0021's other reopen criteria. Defer unsafe upgrades; narrow unsupported functionality or deployment as necessary. |
| A #50 prototype meets conformance and shows a material benefit on the measurements below | Propose the next migration stage and its acceptance budget to Eelco, even if upstream is healthy. |

The cheapest first step is the dependency/semantic inventory and executable
repros, then a small owned-IR adapter and one vertical slice with the current
frontend. A full frontend rewrite or immediate Roc removal is not the first
response. If a necessary type/IR feature is missing, design it first while
the checker stays in its accepted role. N2 is the first comparator because
Rust/ambit already exist here and it can remove the app C ABI; that is an
experiment order, not a selected destination. A fork patch may still be the
cheapest short-term repair. Neither trigger bypasses #439 or acceptance gates.

## Decision

1. **punk owns the public contract.** Syntax, semantics, rules, diagnostics,
   documentation and packages are punk's. Users should not need to write or
   understand Roc. Backend names/source/errors still visible are migration
   debt. Roc packages are supported only through an explicitly approved list
   with reviewed punk interfaces; this ADR expands neither it nor ecosystem
   compatibility.
2. **Choose criteria and triggers, not the final backend.** N1 remains the
   implementation while #50 compares N2 and other credible alternatives.
   This explicitly reopens the eventual choice after ADR 0021, without
   reinstating November's N2 destination or an immediate rewrite. The trigger
   policy above makes replaceability actionable. Eelco accepts each next
   stage; horizon 1 does not wait for a new backend.
3. **Earn frontend authority separately.** First propose owned type
   diagnostics, then an owned typed program IR, then backend selection. The
   query IR is not a whole-program IR. The [ADR 0021 amendment's conditions
   for leaving shadow](0021-keep-roc-as-backend.md#the-next-step-out-of-the-shadow)
   still apply, and leaving shadow still needs its own decision by Eelco.
   This ADR grants no new checker authority and enables no inferred-arity
   rewrites or changed numeric semantics. The typed IR needs its own design.
4. **Keep Roc integration contained.** Continue pinned syncs behind golden
   and conformance tests. Compiler internals belong under `src/punk/roc/`;
   the `project_cli.zig` import of `roc/project_run.zig` across that boundary
   is known debt. The Roc source emitter should be an identifiable backend;
   today knowledge of Roc syntax still runs through `translate.zig`,
   `elm.zig`, `interface.zig` and other frontend modules. Typed IR is the
   later clean split. Runtime glue stays behind a deliberate platform ABI.
   Nothing here changes the prohibition on agent actions on `roc-lang/roc`.
5. **#50 must produce evidence before selecting a backend.** Use the same
   programs, host functionality, capability grants, optimization intent and
   pinned toolchains on at least Roc and one prototype. Publish machine,
   versions, commands, samples and raw results. Distinguish cold toolchain,
   cold app and warm edit/check/build timings; include an agent's diagnostic
   loop and release compilation. Measure stripped app and host/engine sizes,
   container and Hermit images, peak/steady RSS and allocations, startup,
   throughput and tail latency under equal load. Run the footprint comparison
   against hardened Rust/Go (L7), not just an empty executable. Existing
   [host probes](../../bench/server-host/) help measure linkage/build costs;
   they are not yet a two-backend language benchmark.

   Run [#48's conformance suite](https://github.com/eelcoh/punk/issues/48),
   golden behavioural expectations and identical native/browser/Hermit
   cases on **two backends**. Include currying, closures, records/unions,
   recursive data, numeric edges, sharing/update stress, traps, transaction
   rollback, stack/memory limits, capability denial and deterministic
   simulations. Repeat clean builds to check reproducibility and inspect
   error locations/debug traces. Add memory-check/fuzz coverage and audit new
   unsafe boundaries. Snapshot current semantics and separately test each
   accepted semantic change.

   The evaluation must propose explicit acceptable regression budgets for
   latency, memory, artifact size and compile time, agreed by Eelco before
   choosing a winner. It must cost fork maintenance and migration, identify
   target gaps and a maintainer, and demonstrate rollback to Roc. Then run
   both backends in CI through staged migration; remove Roc only after
   conformance, platform safety and operational evidence are accepted. No
   benchmark budget or production switch is pre-approved here.

### Layers between punk and Roc

- **punk, ours today:** syntax/parser, project model and resolved names
  (ADR 0029), P-code rules, query language/IR (ADR 0024), formatting and
  diagnostics. Its type checker stays in shadow under ADR 0021's amendment.
- **Boundary: Roc source text.** Keep it while Roc is the backend. A later
  owned typed program IR (Punk Core) comes before it: generate Roc text from
  that IR, or another backend's input if #50 selects one.
- **Roc backend:** specialization/monomorphization, closures, reference
  counting and in-place reuse, builtins, and code generation through LLVM.
- **Hosts:** Rust on ambit for HTTP, databases and terminal work, with
  browser glue, behind the platform ABI.

After a separately accepted move to owned type diagnostics, Roc's parser,
canonicalization and checker duplicate punk's frontend work in purpose.
They still run: a Roc frontend rejection then means an internal punk bug. Until that
handoff, back-translated Roc errors remain today's migration debt.
Do not bypass those stages by feeding Roc canonical IR or a later internal
representation. Any compile-time saving is unmeasured; that deeper seam
would couple `src/punk/roc/` to changing internals and lose a second check.
The back half cannot be skipped while Roc is the backend; it is the work
Roc saves us. Keep the text boundary and make Roc less visible behind it.

## Consequences

The choice remains open with a falsifiable evaluation and dated escalation
policy. N1 pays continuing integration/ABI risk, N2 emitter/runtime and rustc
cost, N3 the largest compiler ownership burden, Zig/C manual memory safety,
and AOT Wasm an engine/target footprint burden. None wins by branding alone.
The general-purpose ambition preserves explicit platform capabilities and
request isolation; it does not approve any new host API, general FFI or ambit
core change. No implementation follows from accepting this analysis alone.

After acceptance, README and the language reference must describe punk as its
own language with Roc as its current backend. Update `src/punk/llms.in.md`
and regenerate `llms.txt`, keeping today's limitations accurate. That
follow-up completes #510's documentation requirement. Website, book and
package guidance use the same positioning as they are written or revised.

## Sources

All external links below were accessed **2026-12-27**. Undated live docs are
snapshots as of that date; their claims must be rechecked by #50. Publication
dates are stated where the source provides them. Repo evidence is linked at
its point of use; it is distinct from these upstream claims.

- **U1**: [Roc expressions: strictness, reference counting, cycles and opportunistic mutation](https://roc-lang.org/docs/stable/langref/expressions/) (live language reference).
- **U2**: [Perceus: Garbage Free Reference Counting with Reuse](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/) (research report, 2021; results in Koka).
- **U3**: [Rust Rc::make_mut](https://doc.rust-lang.org/std/rc/struct.Rc.html#method.make_mut) (live std docs, 1.101.0).
- **U4**: [Rust Arc: thread safety and clone-on-write](https://doc.rust-lang.org/std/sync/struct.Arc.html) (live std docs, 1.101.0).
- **U5**: [Rust reference cycles can leak](https://doc.rust-lang.org/book/ch15-06-reference-cycles.html) (live Rust Book).
- **U6**: [Garbage collection with LLVM](https://llvm.org/docs/GarbageCollection.html) (live integration guide).
- **U7**: [Unsafe Rust and the safe-language boundary](https://doc.rust-lang.org/book/ch20-01-unsafe-rust.html) (live Rust Book).
- **U8**: [Zig 0.17.1 language reference](https://ziglang.org/documentation/0.17.1/) (versioned; memory management, safety modes and targets).
- **U9**: [Wasmtime security model](https://docs.wasmtime.dev/security.html) (live docs).
- **U10**: [Rust catch_unwind limitations](https://doc.rust-lang.org/std/panic/fn.catch_unwind.html) (live std docs, 1.101.0).
- **U11**: [Roc 0.1.0 announcement](https://rtfeldman.com/roc-0.1.0) (Richard Feldman, 2026-11-30), also advertised on the [Roc home page](https://www.roc-lang.org/).
- **U12**: [How Our Rust-to-Zig Rewrite is Going](https://rtfeldman.com/rust-to-zig) (Richard Feldman, 2026-07-15; rewrite progress and donor-funded contributors).
- **U13**: [Roc Programming Language Foundation](https://www.roc-lang.org/foundation) (live board and mission page; not a staffing or runway statement).
- **U14**: [Rust generic data types and monomorphization](https://doc.rust-lang.org/book/ch10-01-syntax.html) (live Rust Book).
- **U15**: [Rust stability and release channels](https://doc.rust-lang.org/book/appendix-07-nightly-rust.html) (live Rust Book).
- **U16**: [Rust Hermit target guide](https://doc.rust-lang.org/rustc/platform-support/hermit.html) (live rustc docs; Tier 3 and build requirements).
- **U17**: [Rust wasm32-unknown-unknown target guide](https://doc.rust-lang.org/rustc/platform-support/wasm32-unknown-unknown.html) (live rustc docs; Tier 2 and unavailable OS services).
- **U18**: [Cranelift design and supported ISAs](https://cranelift.dev/) (live project description; performance claims concern its workloads).
- **U19**: [Cranelift codegen API](https://docs.rs/cranelift-codegen/latest/cranelift_codegen/) (live docs displaying 0.139.1 at access).
- **U20**: [LLVM features](https://www.llvm.org/Features.html) (live project documentation).
- **U21**: [Zig downloads](https://ziglang.org/download/) (0.17.1 release dated 2026-11-02).
- **U22**: [Wasmtime precompilation](https://docs.wasmtime.dev/examples-pre-compiling-wasm.html) (live AOT guide).
- **U23**: [Wasmtime architecture](https://docs.wasmtime.dev/contributing-architecture.html) (live runtime and unsafe-boundary documentation).
- **U24**: [Wasmtime platform support](https://docs.wasmtime.dev/stability-platform-support.html) (live docs; executable memory and AOT/static-link qualifications).
- **U25**: [Wasmtime release and security-support policy](https://docs.wasmtime.dev/stability-release.html) (live policy).
- **U26**: [Wasmtime minimal embeddings](https://docs.wasmtime.dev/examples-minimal.html) (live guide; examples are not punk AOT size results).
- **U27**: [Rust ABI stability](https://doc.rust-lang.org/reference/items/external-blocks.html) (live Rust Reference; native Rust ABI has no stability guarantee).
- **U28**: [LLVM lld WebAssembly port](https://lld.llvm.org/WebAssembly.html) (live linker documentation).
- **U29**: [Clang undefined-behaviour checks](https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html) (live docs; signed overflow, invalid shifts and pointer accesses).
- **U30**: [LLVM compatibility policy](https://llvm.org/docs/DeveloperPolicy.html#c-api-changes) (live developer policy; C API and IR compatibility).

[U1]: https://roc-lang.org/docs/stable/langref/expressions/
[U2]: https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/
[U3]: https://doc.rust-lang.org/std/rc/struct.Rc.html#method.make_mut
[U4]: https://doc.rust-lang.org/std/sync/struct.Arc.html
[U5]: https://doc.rust-lang.org/book/ch15-06-reference-cycles.html
[U6]: https://llvm.org/docs/GarbageCollection.html
[U7]: https://doc.rust-lang.org/book/ch20-01-unsafe-rust.html
[U8]: https://ziglang.org/documentation/0.17.1/
[U9]: https://docs.wasmtime.dev/security.html
[U10]: https://doc.rust-lang.org/std/panic/fn.catch_unwind.html
[U11]: https://rtfeldman.com/roc-0.1.0
[U12]: https://rtfeldman.com/rust-to-zig
[U13]: https://www.roc-lang.org/foundation
[U14]: https://doc.rust-lang.org/book/ch10-01-syntax.html
[U15]: https://doc.rust-lang.org/book/appendix-07-nightly-rust.html
[U16]: https://doc.rust-lang.org/rustc/platform-support/hermit.html
[U17]: https://doc.rust-lang.org/rustc/platform-support/wasm32-unknown-unknown.html
[U18]: https://cranelift.dev/
[U19]: https://docs.rs/cranelift-codegen/latest/cranelift_codegen/
[U20]: https://www.llvm.org/Features.html
[U21]: https://ziglang.org/download/
[U22]: https://docs.wasmtime.dev/examples-pre-compiling-wasm.html
[U23]: https://docs.wasmtime.dev/contributing-architecture.html
[U24]: https://docs.wasmtime.dev/stability-platform-support.html
[U25]: https://docs.wasmtime.dev/stability-release.html
[U26]: https://docs.wasmtime.dev/examples-minimal.html
[U27]: https://doc.rust-lang.org/reference/items/external-blocks.html
[U28]: https://lld.llvm.org/WebAssembly.html
[U29]: https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html
[U30]: https://llvm.org/docs/DeveloperPolicy.html#c-api-changes
