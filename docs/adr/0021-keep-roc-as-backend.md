# ADR 0021: Keep Roc as punk-lang's Long-Term Compiler Backend

- **Status**: Accepted (2026-12-11). The amendment below on inferred types for arity is Accepted (2026-12-23).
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

## Amendment: inferred types for arity only

- **Status**: Accepted (2026-12-23)
- **Context**: [#415](https://github.com/eelcoh/punk/issues/415), the spike in
  [#355](https://github.com/eelcoh/punk/issues/355)
  ([report](../infer-spike.md)), [#215](https://github.com/eelcoh/punk/issues/215)
  (currying), [ADR 0029](0029-project-model-and-name-resolution.md) (resolved
  names)

### Problem

punk's functions are curried, as in Elm, and Roc's are not. The translator
emulates currying from the syntax: it knows how many parameters a function
definition, a tag and a builtin take, and writes a closure where fewer
arguments are given. Two ordinary Elm patterns need more than the syntax:

1. **A function passed where a function of fewer parameters is expected.**
   `List.map add [1, 2, 3]` with `add : Int -> Int -> Int`. `List.map` asks
   for `a -> b`, so `b` is `Int -> Int`. The translator writes
   `List.map([1, 2, 3], add)` and Roc rejects it: `add` takes two arguments.
2. **A function-typed value called with more arguments than its first
   arrow takes.** Inside `andMap`, `f : a -> b` where `b` is itself a
   function; `f x y` is written `f(x, y)`, and Roc rejects it.

The two other cases from the spike, a tag given fewer values than it takes
and a function in a record field, needed no types and are fixed
([#413](https://github.com/eelcoh/punk/issues/413),
[#414](https://github.com/eelcoh/punk/issues/414)).

The spike built a Hindley-Milner checker over punk's own AST
(`src/punk/infer.zig`). It runs in shadow in CI: on the corpus it accepts 67
of the 70 programs Roc accepts (the 3 differences are translator rewrites
it doesn't model), finds the error in 12 of 12 must-fail programs, and knows
the type of 81% of the names. It types both cases above.

The table above lists "No currying in Roc" as a pain point handled "by arity
in the translator", and "real currying" as a reason to reopen this ADR. This
amendment closes most of that gap without reopening the backend choice.

### Decision

1. **The translator may use the checker's types for arity, and for nothing
   else.** Two rewrites, and only these:
   - **Wrap.** A function of Roc arity *n*, used as a value at a place
     whose type is a function of *k* < *n* parameters, is wrapped one
     parameter at a time: `List.map([1, 2, 3], |x| |y| add(x, y))`.
   - **Call in steps.** A call of a function-typed value whose type takes
     fewer parameters in its first arrow than the call gives is written one
     group at a time: `f(x)(y)`.

   The types decide nothing else: no overloading, no dispatch, no change to
   names, records, numbers or effects.
2. **No type, no change.** Where the checker has no type for the place (an
   unknown name, a structural tag union it doesn't model yet, a translator
   rewrite such as `Db.runAs!`), the output stays what the translator writes
   today. The translator never guesses an arity. When the checker finds a
   type error anywhere in a module, the module is translated as today, and
   Roc reports the error.
3. **Only programs Roc rejects today change.** The rule the translator
   applies: a rewrite happens only where the arity from the inferred type
   differs from the arity the translator derives from the syntax today.
   Those places are exactly today's arity mismatches, so a program that
   builds today translates to the same Roc text, byte for byte. CI proves
   it: the golden outputs and the corpus are translated with and without
   the types, and must be identical apart from the new cases in
   `test/infer/`.
4. **Roc stays the backend and the final type checker.** Error messages stay
   Roc's, translated back as today. The checker's own errors are not shown to
   users; they only switch the rewrites off for that module (point 2).
5. **The rewrites are switched on only when all of these hold.** Until then
   the implementation may land, but its output change is off outside its
   own tests:
   - The shadow run agrees on the whole corpus: `test/infer/known.txt` is
     empty, or holds only translator rewrites the checker has a typing rule
     for.
   - Structural tag unions are typed (open and closed unions in punk
     annotations, and Roc's `[OutOfBounds]`-style unions in signatures).
   - The JSON package's modules are typed.
   - Types are identified by their resolved symbol
     ([ADR 0029](0029-project-model-and-name-resolution.md) step d,
     [#391](https://github.com/eelcoh/punk/issues/391)), not by their last
     name, and the conformance check's split variants are a second corpus
     for the shadow run.

### The next step out of the shadow

After arity, the step that matters is for the checker to report type
errors itself, in Elm's style, before Roc sees the code. That is not decided
here; it needs its own decision by Eelco. It may be proposed once all of
these hold:

- **Coverage.** Nearly every name has a type: at least 98% of the corpus's
  names, with structural tag unions and the JSON package included.
- **Agreement over time.** The shadow run, on the corpus and the
  conformance split variants, has agreed with Roc on every CI run of `main`
  for four weeks in a row, with no unexplained difference. The record is
  kept by CI: each run of `main` uploads the shadow run's JSON summary as
  an artifact, and a weekly job appends the week's result to an issue
  (like the weekly `rust-audit` report), so the four weeks can be read
  back.
- **Message quality.** On the must-fail set, grown to at least 30 programs
  that cover the error kinds in the spike's table, each of the checker's
  messages is at least as precise as Roc's (translated back): it points at
  the same or a better place, and names the types in punk's terms. The
  comparison is a table in the proposal, as in the spike report.

The numbers (98%, four weeks, 30 programs) are this amendment's proposal and
can be tuned when the step is proposed. The point is that the checker has a
stated way out of the shadow, so it does not stay there forever, and that
each step is earned on measurements. This fits the long-term goal of a typed
layer of punk's own; it does not reopen the backend choice.

### Consequences

- The row "No currying in Roc" in the pain-point table becomes: currying is
  emulated from the syntax, and from inferred types where the syntax is not
  enough (this amendment). Partial application across module boundaries
  works once the imported module's types are known.
- The reopen criterion "real currying can't be done on top of Roc" is met
  on top of Roc, as far as arity goes.
- The checker's verdicts must be deterministic, since output now depends
  on them: no dependence on the order of files or directories, or of hash
  maps (as with the `HttpCore.Request` collision fixed in #410). A test
  checks the same verdicts for the corpus read in reverse order.
- The checker moves from an experiment into the compiler path. It must stay
  cheap: `Builtin.roc` is loaded once per process, not once per file (the
  spike measured about 50 ms per file, mostly that load).
- A translator rewrite that the checker doesn't model is a place where no
  types are used. New rewrites get a typing rule, or are listed in
  `test/infer/known.txt` with the reason.
- `llms.txt` says "Functions are curried, as in Elm". The implementation
  adds the two cases to its examples once the rewrites are on, and until
  then names them as a known gap.

### Implementation

A separate issue, once this amendment is accepted, after
[#406](https://github.com/eelcoh/punk/issues/406) and
[#391](https://github.com/eelcoh/punk/issues/391):

1. The checker records, per call site and per function-valued argument, the
   expected arity; the translator reads it through the resolver.
2. The two rewrites, with golden examples for `List.map add xs` and an
   `andMap` pipeline, and the byte-for-byte check of point 3.
3. The switch of point 5, on only when its conditions are met.
