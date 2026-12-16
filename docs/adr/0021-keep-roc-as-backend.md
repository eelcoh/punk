# ADR 0021: Keep Roc as punk-lang's Long-Term Compiler Backend

- **Status**: Accepted (2026-12-11)
- **Context**: Roadmap goal L ("After Roc", 2026-11-24, design in `stap10-na-roc.md`), [#50](https://github.com/eelcoh/punk/issues/50) and its work streams [#43](https://github.com/eelcoh/punk/issues/43)–[#49](https://github.com/eelcoh/punk/issues/49), robust JSON API priority [#19](https://github.com/eelcoh/punk/issues/19)
- **Supersedes**: the 2026-11-24 choice of end state N2 (own Rust compiler via Punk Core), recorded only in `stap10-na-roc.md` and roadmap goal L, never as an ADR
- **Related**: [ADR 0022](0022-toolchain-simplification.md) (toolchain), [ADR 0023](0023-ambit-roc-platforms.md) (ambit as Roc platform foundation), [ADR 0024](0024-query-ir-rendered-by-platform.md) (query DSL as data)

## Context

punk-lang is a translator in front of Roc. `.punk` files are parsed, checked
(rules P1xx–P5xx, the query language, migrations, capabilities) and turned
into Roc source by `src/punk/`. Roc's compiler does the rest: names, type
inference, monomorphization, reference counting and native code generation.
The platform hosts are Rust on ambit and talk to the compiled app through
Roc's C ABI (`platforms/roc-abi`).

On 2026-11-24 the chosen end state was **N2**: our own compiler in Rust,
with a typed intermediate form (Punk Core) that generates safe Rust and builds
together with the ambit host in one `cargo build`. Roc, Zig and the C ABI
would disappear. The roadmap staged this as L1–L8; L2–L6 build the new
compiler (frontend in Rust, shadow type checker, leading type checker, Rust
backend, Roc removed).

Since then:

- Block K (scope, security model, benchmark, fixes, simulations, capability
  manifest) is done, and the robust-API work is well underway.
- Two of the Roc pain points that motivated N2 have been contained on the
  platform side: an integer overflow or other trap now ends only its request
  ([ADR 0009](0009-request-isolation.md)), and so does a stack overflow on
  Linux ([ADR 0011](0011-linux-request-stack-overflow.md)).
- Roc works for what punk does today. The friction people actually feel is
  the toolchain: Zig, Rust/cargo and the Roc compiler all show up somewhere
  (see ADR 0022).
- L2–L6 is the largest item on the roadmap (a type checker with good errors,
  a Rust backend and a runtime) and contributes nothing to the current
  priority, a solid JSON API on Postgres and Mongo deployable as container and
  unikernel.

The question is whether to keep N2 as the plan of record, or to keep Roc as
the engine for the foreseeable future and spend the effort elsewhere.

The non-negotiable principles from `stap10-na-roc.md` section 1 are not in
question: static types, effects only through platform capabilities, punk's
rules, native compilation (no interpreter as main engine), a small footprint
including the unikernel, capabilities that drive the deployment artifact, and
Rust + ambit as the host foundation. All of these hold with Roc as backend.

## Options considered

### A. Continue L2–L6 as planned (N2)

- *Pros*: removes Zig, Roc and the C ABI in the end; real currying and Elm
  number semantics; error messages fully our own; one `cargo build`.
- *Cons*: by far the largest piece of work on the roadmap, with no user-visible
  gain until late phases; competes with the robust-API and toolchain work;
  the shadow type checker must reach parity with Roc on the whole corpus before
  it pays off.

### B. Keep punk as the language, Roc as the long-term engine; park L2–L6 (proposed)

- *Pros*: effort goes to what users and agents feel (toolchain, platforms,
  databases); we keep benefiting from upstream Roc's work on the type checker,
  code generation and targets; the decision is reversible because the punk
  language, rules and tests stay independent of Roc.
- *Cons*: we keep Roc's limits (listed below) and its pre-1.0 churn; some
  research issues that need our own typed IR (#43, #44) stay paper.

### C. Drop the punk syntax and write plain Roc

- *Pros*: no translator to maintain.
- *Cons*: loses what punk adds (Elm syntax, the rule layer, the query language,
  migrations, capabilities, `punk fmt`, `check --json`). Eelco does not want to
  write Roc. Rejected.

## Decision

1. **punk stays the language.** Syntax, rules, the query language, migrations,
   capabilities, `punk fmt`, `punk check --json` and `punk review` remain
   punk's own and are the public contract.
2. **Roc is the long-term compiler backend.** We park roadmap phases L2–L6.
   Parked means: no work is planned on them and they don't block anything,
   but the design in `stap10-na-roc.md` stays as the reserve plan. N2 is no
   longer the chosen end state.
3. **We keep:**
   - **L1** as a normative language specification (prose plus conformance
     tests, [#48](https://github.com/eelcoh/punk/issues/48)). Punk Core as a
     data structure is only built if L2 is ever resumed.
   - **L7**, the footprint benchmark against hardened Go and Rust containers.
     It measures the current stack and is independent of this choice.
   - **L8** is delivered through K6 (`punk.toml` and `capabilities.json`) and
     continues there.
4. **Keep the door open.** To keep a later move to Rust cheap:
   - Roc-specific constructs do not leak into punk syntax or into
     `llms.txt`; the punk language reference describes punk semantics, not
     Roc's.
   - The golden tests, conformance fixtures and `expect!` tests describe
     behaviour in punk terms, so they can judge any backend.
   - The Roc-specific runtime glue stays small and in one place (`roc-abi`,
     moving per [ADR 0023](0023-ambit-roc-platforms.md)).
5. **Upstream policy stays.** Agents never push, open PRs or comment on
   `roc-lang/roc`. Where an upstream fix would help, we write an issue draft
   in the project files that Eelco may file himself.

### Roc pain points we accept, and how we handle them

| Pain point | Handling |
| --- | --- |
| Pre-1.0 language that moves every few weeks | Accept. The compiler is pinned to one commit of `eelcoh/roc` and the upstream merge runs on the 1st and 15th behind the golden tests (`.github/workflows/punk.yml`, job `upstream`). |
| Integer overflow in `+ - *` traps | Mitigated: servers end only that request ([ADR 0009](0009-request-isolation.md)); CLI/TUI programs stop. Checked operations as a library ([#53](https://github.com/eelcoh/punk/issues/53)). Elm's wrapping semantics stay out of reach ([ADR 0001](0001-integer-overflow.md)). |
| Stack overflow on deep recursion | Mitigated on Linux and on Hermit x86-64 ([ADR 0011](0011-linux-request-stack-overflow.md) and its Hermit amendment, [#214](https://github.com/eelcoh/punk/issues/214)): the request answers 500 and the server keeps running. Hermit needs a small patch to the vendored kernel. Originally a reopen criterion below; the criterion now holds only if that patch can't be carried forward. |
| No ordering on `Str` | Not done yet. Plan: a `compare` on text in punk's standard library that compares UTF-8 bytes, without upstream changes ([#207](https://github.com/eelcoh/punk/issues/207)). |
| `==` on recursive types | Worked around in the translation ([#5](https://github.com/eelcoh/punk/issues/5)); upstream issue draft only. |
| Error messages in Roc terms | Keep translating them back ([#6](https://github.com/eelcoh/punk/issues/6)) and keep moving checks into punk's own rules, so most mistakes are reported before Roc sees the code. |
| No currying in Roc | Keep emulating it by arity in the translator; partial application across module boundaries remains a known gap. |
| Zig in the contributor toolchain | Accept for contributors (Roc's compiler is Zig); remove it from the app developer's path ([ADR 0022](0022-toolchain-simplification.md)). |

### When to reopen this decision

Reopen L2–L6 (and this ADR) when one of these becomes true:

- Upstream merges regularly cost more than a day of work, or upstream drops
  something punk depends on: the platform model, prebuilt hosts, the
  freestanding `x64v1elf` target used for Hermit, or the musl targets.
- The agent benchmark (K3) shows Roc-originated error messages as a main cost
  for agents, after back-translation.
- The L7 footprint benchmark shows Roc's runtime or code generation as the main reason punk loses to hardened Rust or Go on footprint, which would undercut "security by reduction".
- Stack overflow on Hermit can't be contained with Roc as backend (#157).
  Contained since #214 with a vendored kernel patch; this criterion returns if
  the patch can't be carried to a newer Hermit.
- A language feature that matters to Eelco (for example refinement types,
  #44, or real currying) can't be done on top of Roc.

## Consequences

- The roadmap marks L2–L6 as parked and N2 as reserve plan. Issue #50 and the
  work streams that need our own typed IR (#43, #44) are labelled parked;
  #45–#49 continue where they don't need a new compiler (numbers policy,
  conformance suite, benchmarks).
- No code changes follow from this ADR alone. ADR 0022–0024 describe where the
  effort goes instead.
- The upstream-sync job must keep working; the `ROC_PUSH_TOKEN` secret and the
  repository setting that lets Actions open PRs become more important, since
  Roc stays for the long term.
- If the decision is reopened later, the design in `stap10-na-roc.md` is the
  starting point; nothing in it is deleted.
