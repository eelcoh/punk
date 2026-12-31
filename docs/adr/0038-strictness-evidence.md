# ADR 0038: Evidence Before Extending Strictness in punk-lang

- **Status**: Proposed; no acceptance or language implementation authorized
- **Context**: [#44](https://github.com/eelcoh/punk/issues/44)
- **Related**: [ADR 0036](0036-strict-arithmetic.md), [ADR 0037](0037-maybe-and-result.md), [ADR 0034](0034-punk-language-and-backends.md), [ADR 0021](0021-keep-roc-as-backend.md)

## Context

The accepted arithmetic policy reports local partial operations and requires
checked operations or small constant proofs in strict modules. It deliberately
does not certify arbitrary callees or infer input ranges. #44 asks whether
refinements can reduce the resulting explicit error handling, and whether a
function's ability to fail should be visible separately from its effects.

ADR 0036 is accepted, but its implementation (#511) is not in this baseline.
A source inventory cannot substitute for measurements with that policy enabled.
The report must keep these two kinds of evidence separate. The shadow checker
provides useful research information, but accepting this proposal must not
silently promote it to an authoritative compiler check.

## Options considered

1. Add predicate syntax and a solver before measuring migration costs. This
   risks a large new language/checker commitment without evidence of benefit.
2. Compare checked constructors and opaque domain types, where representation
   hiding can actually be enforced, with the existing `Result`/`Maybe`
   interfaces. This supplies a useful comparison baseline;
   checking the constructors remains real work, and representation hiding
   alone does not prove their bodies safe.
3. Evaluate progressively stronger local proofs against actual strict-mode
   diagnostics before choosing any new surface (recommended).

A spelling or symbol for unsafe functions is a comparison option only.
Eelco's current preference is to express possible failure through `Result`
(or absence through `Maybe`), without another name suffix.

## Proposed decision

Approve an evidence process, not a refinement syntax, solver dependency,
unsafe marker, library API change or whole-program safety certificate:

1. Freeze a commit, corpus, numeric semantics and operation inventory. Publish
   every counted site with its original source position. Keep intentional
   failure tests and generated scaffolds distinguishable from production code.
2. When #511 is available, enable ADR 0036 exactly as accepted. Record checked,
   proven-safe and unproven sites per owner, policy exclusions, actual edits,
   new propagation/match steps and changed public signatures. A baseline
   collected before that implementation is labelled preliminary.
3. Compare existing checked/domain-type code, bounded local range/nonzero
   proofs and a separate solver-based research option on the same obligations.
   Check every bounded intermediate, including signed minimum division.
   Timeout or unsupported facts yield unproven, never assumed safe.
4. Measure cold/warm check time, peak memory, diagnostic quality and edit
   counts before proposing a production proof engine. Keep input validation,
   absence, domain errors, traps and resource exhaustion distinct.
5. Bring a separate, concrete language decision to Eelco only after that
   evidence exists. Show type-only and tooling-only options and their caller
   costs. Include a compatible migration and a rollback to checked results.

All experiments stay in punk's front end or standalone research tools.
Roc source remains the backend boundary; ambit and upstream Roc are unchanged.
Neither a `Result` return type nor the word “safe” excuses partial operations
inside the function. Runtime request isolation remains necessary.

## Acceptance and consequences

The research output belongs in `docs/research/`. It must distinguish numbers
actually measured from manual proof examples, syntactic candidates and pending
strict-mode results. Primary-source comparisons cover LiquidHaskell, F*,
Ada/SPARK, Rust's `NonZero` and Elm's domain-type approach.

This proposal does not settle whether safety is inferred or declared, whether
refinements become public types, or how they appear in tooling. Eelco decides
that surface. A report may recommend a small next experiment without claiming
that a new feature already exists or that a successful check implies termination,
absence of memory exhaustion, reliable external systems or valid business rules.
