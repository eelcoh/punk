# Strictness and refinement research for punk-lang: preliminary evidence

Status: research only, part of [#44](https://github.com/eelcoh/punk/issues/44).
[The architect's stage boundary](https://github.com/eelcoh/punk/issues/44#issuecomment-8243436709)
keeps this first stage to the report. Actual strict-mode measurements follow
#511; an ADR recommendation is revisited after those numbers, and only then
is an ADR written for Eelco. This report does not choose a language surface
or implement a checker.

The useful next question is how much explicit error handling a small,
understandable proof system can remove. It is not yet possible to answer
that with strict-mode measurements: [ADR 0036](../adr/0036-strict-arithmetic.md)
is accepted, but #511 is not implemented on this baseline. The source census
below is actual, reproducible data; the number of required strict-mode
rewrites and the number discharged by refinements remain **unmeasured**.

## Baseline and reproduction

Baseline: `0f5759701ed32fb221a5c801267b16f00423d6e8` (main after #660),
Zig `0.17.1`. #658 / ADR 0037's remaining library changes are not in it.
The census uses punk's real lexer without modifying its frontend. Run from
the repository root, with the pinned Zig on PATH:

```sh
python3 docs/research/strictness_census.py --selftest
python3 docs/research/strictness_census.py --check
```

Running without an option regenerates
[strictness-census.json](strictness-census.json). Inspect the source hashes
and baseline before accepting regeneration. The file records every input's
SHA-256, the lexer hash, tool version, aggregate counts and all 1,521 matching
tokens with file, byte column, line and an owner hint. Source files are the
tracked `.punk` files under `examples/`, `packages/` and
`tools/new/workspace/`. Temporary/generated build output is excluded.

| Corpus | Files | Arithmetic tokens | Checked-name spellings | Other numeric-name spellings | Container-name spellings | Result/Ok/Err tokens | Maybe/Just/Nothing tokens | try spellings |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Examples | 62 | 160 | 65 | 32 | 35 | 381 | 246 | 73 |
| Bundled JSON/Markdown package sources | 5 | 194 | 0 | 16 | 2 | 153 | 99 | 46 |
| Workspace domain scaffold | 5 | 0 | 0 | 2 | 1 | 5 | 11 | 0 |

Arithmetic token breakdown: examples have 48 `+`, 58 `-`, 29 `*`, 18 `//`
and 7 `%`; packages have 146 `+`, 33 `-`, 6 `*`, 7 `//` and 2 `%`.
The selected `/` and `^` tokens do not occur in these corpora.

These are **lexical candidates**, not unique runtime operations, integer
failures, required `Result` steps, proof obligations or migration edits:

- Types, aliases and builtin identities are not resolved. A numeric spelling
  can name a user function. Unqualified/aliased operations can be missed.
- Unary minus includes negative literals. `Dec`, integers and generic numbers
  are not distinguished. Literals and guarded expressions are not proved.
- Result/Maybe counts include signatures, patterns, constructors and tests;
  they do not count error-handling branches or additional work needed.
- Comments, character literals and string bodies are excluded by the lexer.
  Expressions inside interpolated strings are consequently not inventoried.
- `owner_hint` follows top-level tokens and `expect` lines, not a resolved
  function/handler AST. It is only an aid for looking at the source.
- Intentional arithmetic tests are included. A large example total does not
  imply the same cost for production handlers. SQL/Mongo arithmetic, generated
  runtime code and trusted builtin implementations are outside this census.

There is no stdlib strict-mode result here. The five package files are not
Roc's builtin implementation or all platform code. The eventual numeric
inventory must include all widths, named operations, function values,
conversions and shifts required by ADR 0036, with trusted primitives and
policy exclusions reported separately. This tool does not stand in for it.

## What the repository already shows

The neutral domain sample in
[Scores.punk](../../tools/new/workspace/server/src/Scores.punk) computes
exact/winner points with equality and `compare`, not subtracting scores.
Its five-file workspace has zero selected arithmetic tokens. This is a
concrete example where using a comparison removes a potential overflow
without introducing refinements. It is not a proof of whole-program safety.

The browser's `toPrediction` has two `String.toInt` spellings and already
matches `Just`/`Nothing`. Parsing input needs a failure/absence branch even
if later arithmetic is proved safe. The contract decoder's validation and
host/database failures likewise remain boundary work. Refinements move
validation to a constructor; they do not make untrusted input valid.

An Elm-style opaque wrapper is a comparison option, not a certificate already
established for punk. Its backend uses structural tags; this study has not
proved that hiding a constructor prevents a caller manufacturing a wrapper.
A domain-type experiment must test that negative case and all update paths
before relying on representation hiding.

Existing checked integer helpers take the right operand first. A caller can
write `subtotal |> Int.checkedAdd fee` and handle, return or propagate the
result. Wrapping raw `subtotal + fee` in `Ok` cannot prevent overflow. A
`Result` return type does not establish that the function's body avoids traps.

Also distinguish absence from traps: under ADR 0037, `List.head`'s `Maybe`
represents an empty list. Calling it is not itself an unchecked indexing
trap. A non-empty representation could eliminate an absence case, but that
is a different benefit from removing an arithmetic trap.

## Which refinements might pay off

The following are manual obligations and design examples, not measured
compiler proofs or proposed syntax:

| Property | What it could remove | What it does not prove |
| --- | --- | --- |
| Nonzero divisor | Zero-divisor handling for remainder; part of division handling | Signed `MIN // -1` still overflows. Decimal result overflow can remain. |
| Bounded integers, e.g. 0 through 100 | Overflow checks when every intermediate stays in the target range | Adding two arbitrary bounded-width integers still needs a bound on the result. |
| Non-empty list | Empty case of a head operation | Arbitrary indexing, termination, or a head API returning the bare element already existing in punk |
| Bounded string length | A validated domain/input-size condition in a named unit | UTF-8 bytes versus characters, encoded JSON size, allocation overhead, or all memory use |
| Related record fields | Invariants such as `0 <= reserved <= available` | An arbitrary record update preserving that relation |

For example, an `I64` value restricted to `0..99`, incremented once, has a
result in `1..100`. Two `I64` values each in `0..100` have a difference in
`-100..100`. These bounds fit, but the checker must establish both input
facts and check bounded intermediates. For full signed division, nonzero is
insufficient: also exclude the `(MIN, -1)` pair. Remainder follows the
separate accepted `MIN % -1 == 0` rule.

A reservation update can check `0 <= quantity <= available - reserved`
after validating `0 <= reserved <= available`. That establishes the new
reservation bound; a generic record update cannot inherit the old proof.
Keep the constructor and update function together. A record-field predicate
that mentions another field needs a relational proof, not two independent
field ranges.

The initial ADR 0036 proof engine deliberately does not use these variable
range facts. They are possible later extensions, not capabilities to claim
in the first strict-mode release.

## Primary-source comparison

These systems suggest different costs and proof boundaries; this is a
literature comparison, not a benchmark of their tools on punk programs.

| Approach | Relevant mechanism | Consequence for punk |
| --- | --- | --- |
| [Freeman and Pfenning, Refinement Types for ML (1991)](https://www.cs.cmu.edu/~fp/papers/pldi91.pdf) | Refine algebraic datatype structure with a decidable refinement discipline | Non-empty structures need not begin with arbitrary arithmetic predicates or a general solver. |
| [Rondon, Kawaguchi and Jhala, Liquid Types (2008)](https://patrickrondon.com/research/papers/liquid-types-pldi08.pdf) | Combine ML inference with predicate abstraction over logical qualifiers | Automatic refinements have a chosen logic and inference machinery; this is substantially more than annotating a type name. |
| [LiquidHaskell tutorial](https://ucsd-progsys.github.io/liquidhaskell-tutorial/Tutorial_01_Introduction.html) | Predicate-enriched types and SMT-backed obligations, including container bounds | Expressive library contracts are possible, with annotation, solver and trusted-library costs to evaluate. |
| [F* introduction](https://fstar-lang.org/tutorial/book/part1/part1_getting_off_the_ground.html), [effect refinements](https://fstar-lang.org/tutorial/book/part4/part4_pure.html) | Refinement subtyping plus computation specifications with pre/postconditions | Value facts and effect properties are distinct. A proof-oriented language can expose much more machinery than punk should assume its users want. |
| [SPARK proof-check inventory](https://docs.adacore.com/live/wave/spark2014/html/spark2014_ug/en/source/proof_checks_table.html) | Explicit obligations for overflow, range, indexing, division and contracts | Publish the exact checked properties; “safe” is too broad without an obligation inventory. |
| [Rust NonZero](https://doc.rust-lang.org/std/num/struct.NonZero.html) | A domain representation excludes zero, while checked operations still report overflow | A useful property can survive ordinary APIs without proving every arithmetic expression safe. Nonzero and no-overflow are separate facts. |
| [Elm custom types](https://guide.elm-lang.org/types/custom_types) | Model valid alternatives explicitly; module APIs can control construction | A small domain API is the baseline to compare against new compiler machinery. It does not automatically verify the constructor's arithmetic. |

The 1991 datatype refinement approach should not be conflated with the 2008
predicate-abstraction approach. Likewise, proving arithmetic over mathematical
integers does not prove operations on bounded `I64`: the intermediate bounds
are additional obligations. None of these comparisons establishes a compile-time
budget or a complete safety argument for punk's FFI, hosts or runtime.

## Separate effects, explicit failure and proof scope

A pure function can return `Result`; an effectful operation can succeed with
no domain error. Keep those axes separate. Options for discussion:

1. **Type-only baseline (Eelco's preference):** possible domain failure returns
   `Result`, absence returns `Maybe`. The caller matches, propagates or returns
   it. Audit/check the body too; the signature alone is no safety certificate.
2. **Inferred tooling property:** show local unproven operations and policy
   exclusions in `punk check`/editor information. It adds no spelling, but
   local inventory must not be presented as transitive call safety.
3. **Declared proof contract:** a domain type or function pre/postcondition
   allows callers to supply evidence instead of another error branch. This
   needs rules for public contracts, recursion, higher-order calls and unknown
   dependencies. No concrete annotation syntax is chosen here.
4. **Name/symbol marker:** visually signals a property, but adds the noise
   Eelco wants to reduce and can become stale unless the compiler enforces it.
   Include it for comparison, not as the recommended baseline.

A safe caller of a potentially failing callee needs either a handled result
or a proved precondition under a documented contract. Merely labelling the
caller safe cannot discharge the callee's work. A check limited to a module's
own source still needs to list external/dependency policy boundaries.

If contracts are introduced, strengthening an input precondition breaks
callers that previously satisfied it. Weakening an output guarantee can break
callers relying on that guarantee. An AI-generated edit must be compared by
these implications, not only by type-name or function-name equality. Unsupported
implications remain unproven. Erasing a checked domain wrapper at code generation
would require preserving its validation and update rules at all boundaries.

## Cost and the next measurement

The engineering-cost order is a hypothesis: existing domain APIs and bounded
local proofs are smaller changes than general predicate inference, relational
records and solver-backed public contracts. There are **no comparative compile-time,
RSS, solver-timeout or agent-loop measurements** in this report yet. No latency
numbers or production budgets are implied by that ordering.

After #511 and the library changes are merged:

1. Re-freeze the corpus, rerun the census and enable the actual strict policy.
   Do not count changes caused by ADR 0037 as refinement benefits.
2. Publish source-owner diagnostics and explicit policy exclusions. Separate
   production bodies, tests and trusted primitives. Record complete inventories.
3. Produce the minimal correct checked rewrite, counting new error propagation,
   matches, constructors, public signature changes and lines edited. A token
   count cannot predict this: one constructor may cover many uses, while one
   operation can affect many callers.
4. Apply each candidate proof to the same obligations; publish successes,
   counterexamples and unproven/time-limited cases. Include signed bounds,
   empty lists, invalid input, record updates and negative controls.
5. Measure cold/warm check time, peak memory and an agent's correction loop on
   pinned tools. Diagnostics should explain the missing fact in source terms,
   show a checked alternative and never suggest increasing solver fuel as the
   only ordinary user's remedy.

Recommendation for review: use the existing Result/Maybe/domain-API baseline
and evaluate a small local range/nonzero experiment first, without a new symbol.
Keep SMT and public refinement syntax as comparison options until the actual
strict-mode migration cost justifies them. All checking belongs before the
Roc text backend boundary under ADR 0034. The shadow checker's authority and
ambit's API remain unchanged.

The pending #511 measurement is a completion gate for #44, not a zero result.
This preliminary report should not close the research issue. Termination,
resource exhaustion, external failures and arbitrary business correctness are
also not guaranteed merely by removing the inventoried arithmetic traps.
