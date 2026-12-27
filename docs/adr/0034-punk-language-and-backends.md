# ADR 0034: punk-lang, an Independent Language with a Replaceable Backend

- **Status**: Proposed
- **Context**: [#510](https://github.com/eelcoh/punk/issues/510), horizon 2 direction (2026-12-26), general-purpose goal [#520](https://github.com/eelcoh/punk/issues/520)
- **Related**: [ADR 0021](0021-keep-roc-as-backend.md) (retain Roc and earn each step out of shadow), [ADR 0029](0029-project-model-and-name-resolution.md) (project model and resolved names), [ADR 0024](0024-query-ir-rendered-by-platform.md) (query IR), [ADR 0028](0028-tui-host-commands-and-jobs.md) (host boundary)

## Context

punk-lang already owns its parser, project model, name resolution, rules,
query IR and platforms with Rust hosts on ambit. Its type checker runs in
shadow; Roc remains the final type checker and compiler backend. These are
implementation stages of a language of our own, rather than a commitment to
Roc's language or ecosystem.

ADR 0021 chose this separation and parked a compiler rewrite. Its title and
references to a future Rust backend can nevertheless read as a permanent
backend choice. We need an explicit direction for the language reference,
packages, website and book, without making a rewrite a prerequisite for
shipping useful applications.

Servers, TUIs, CLIs and browser apps are today's starting point. The broader
goal is a general-purpose language: application logic should be expressible
in punk and reusable across those entry points, rather than moving to Rust
whenever it needs a different host. Crossload's remaining Rust code exposed
gaps collected in #520; it is a useful test case, not the language's scope.

## Options considered

### A. Treat punk as a Roc dialect

Roc's semantics and ecosystem would define the public boundary. This makes
the implementation easy to explain but gives up ownership of the language,
diagnostics and package contract. It conflicts with ADR 0021's decision that
punk stays the language.

### B. Own the language and replace the backend in stages, if needed (chosen)

Keep shipping with Roc while building a frontend that describes punk in its
own terms. Each stage has its own evidence and decision. This preserves the
current investment and makes a later backend comparison meaningful.

### C. Replace Roc now

This would bring every compiler and runtime responsibility into the project
at once. There is no backend evaluation that justifies that cost today, and
it would compete with useful language and platform work. Rejected.

## Decision

1. **punk owns the public contract.** Syntax, semantics, rules, diagnostics,
   documentation and packages are punk's. Users should never need to write
   or understand Roc to use punk. Roc names, generated source and backend
   errors that still surface are migration debt, not the intended API.
   Roc packages are supported only from an explicitly approved list, with
   their punk-facing interfaces reviewed; arbitrary Roc ecosystem
   compatibility is not a goal. This ADR does not expand that list.
2. **Roc stays the current, replaceable backend.** This clarifies ADR 0021's
   long-term direction: keeping Roc is a valid outcome, not a promise to
   keep it forever. Its decision to park an immediate rewrite remains.
   Earlier descriptions of an eventual Rust compiler are reserve designs,
   not a selected destination. Backend changes must preserve punk's
   behaviour and platform contracts, including request isolation.
3. **Proceed in earned stages.** First propose punk's own type diagnostics,
   then its own typed program IR, then evaluate backend choices. The query
   IR of ADR 0024 is already ours; it is not that whole-program typed IR.
   The [ADR 0021 amendment's conditions for leaving shadow](0021-keep-roc-as-backend.md#the-next-step-out-of-the-shadow)
   still apply, and leaving shadow still needs its own decision by Eelco.
   This ADR grants no new authority to the checker and does not enable
   inferred-arity rewrites or relax their separate gates. A typed program
   IR needs its own design.
   Backend research belongs to [#50](https://github.com/eelcoh/punk/issues/50);
   retaining Roc or targeting, for example, Zig or C is decided later.
4. **Broaden what punk programs can do through explicit capabilities.**
   Pure domain logic and orchestration belong in punk where practical.
   Hosts retain native resource ownership, OS and device access, native
   library bindings and the trusted runtime. Files, processes, networking
   and concurrency must cross deliberate platform boundaries; being
   general-purpose does not grant ambient I/O or unrestricted FFI.
   Typed host commands (ADR 0028) remain the existing TUI extension path.
   Shared logic across entry points, binary files and other missing
   capabilities need separate designs under #520. No new capability,
   general FFI, host API or change to ambit's core API is approved here.
5. **Keep Roc integration contained while we use it.** Continue pinned
   upstream syncs behind golden and conformance tests. There are two layers:

   - Roc's compiler internals belong under `src/punk/roc/`. The existing
     `project_cli.zig` import of `roc/project_run.zig` across that boundary
     is known debt; this docs-only ADR does not change it.
   - The Roc source emitter is a backend and should be identifiable as one
     that another backend can replace. Today, Roc language knowledge still
     runs through `translate.zig`, `elm.zig`, `interface.zig` and other
     frontend modules. A later typed program IR makes that separation clean.

   Backend runtime glue stays behind the platform ABI boundary. Tests
   describe punk behaviour so they can judge another backend. The
   prohibition on agent actions on `roc-lang/roc` remains unchanged.

## Consequences

- This records horizon 2 direction, not a compiler implementation or a
  schedule. Horizon 1 work does not wait for a new backend.
- After acceptance, README and the language reference must describe punk
  as its own language using Roc as its current backend. Update
  `src/punk/llms.in.md` and regenerate `llms.txt`; keep statements about
  today's limitations accurate. That follow-up completes #510's public
  documentation requirement. Website, book and package guidance follow
  the same positioning as they are written or revised.
- Diagnostics, typed IR, backend evaluation and general-purpose capability
  work remain separately reviewable decisions. This proposal changes no
  code, package support, numeric semantics or security guarantees.
