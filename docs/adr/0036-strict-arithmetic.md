# ADR 0036: Explicit Arithmetic Failure in punk-lang

- **Status**: Accepted (2026-12-30)
- **Acceptance**: Eelco accepted at 20:38 UTC, [confirmed by Claude](https://github.com/eelcoh/punk/pull/652#issuecomment-8233971694)
- **Context**: [#511](https://github.com/eelcoh/punk/issues/511), horizon 2; arithmetic semantics decided in [#45](https://github.com/eelcoh/punk/issues/45) and implemented in #534, #548 and #554
- **Related**: [ADR 0001](0001-integer-overflow.md), [ADR 0009](0009-request-isolation.md), [ADR 0021](0021-keep-roc-as-backend.md), [ADR 0029](0029-project-model-and-name-resolution.md), [ADR 0034](0034-punk-language-and-backends.md), [ADR 0035](0035-no-type-classes.md)

## Summary

Report every potentially partial arithmetic operation per function or handler.
Opt-in strict mode per project or module rejects unproven operations with
P107 and suggests checked alternatives. The first proofs cover constants and
exact widening conversions; missing information never counts as safe. Numeric
runtime behavior and the shadow checker's authority remain unchanged.

## Context

Arithmetic errors trap. They never silently wrap, saturate or return zero.
On a server the request boundary turns a trap into a 500 and rolls back that
request. This protects other requests, but does not help the author handle an
invalid quantity or a total that does not fit.

The checked integer functions already return `Result`. Instructions asking
agents to use them cannot enforce that choice. A compiler report should make
partial arithmetic visible, and an opt-in policy should require authors to
handle failure or use operations the compiler can prove safe.

This decision adds that policy without changing arithmetic semantics, adding
refinement types (#44), or making the shadow type checker authoritative.
It is an ADR-only step: the report, configuration, diagnostics and examples
below describe accepted behavior to implement, not commands available today.

## Options considered

**A. Agent instructions only.** Cheap, but a missed instruction produces an
ordinary trap. It does not meet #511's enforcement requirement.

**B. Reject every arithmetic operator.** Simple, but rejects constant
calculations and operations that cannot trap. It also misses named operations,
aliases and partially applied functions unless those are checked too.

**C. Infer input ranges or add refinement types now.** Could permit many more
ordinary expressions, but needs a substantially larger proof system. This is
horizon 3 work and would hold up the useful, smaller rule.

**D. Report partial arithmetic and enforce explicit failure where selected
(chosen).** Start with a conservative operation classifier and constant
proofs. Missing information must never count as a proof of safety. Keep the
runtime request boundary as defense in depth.

## Decision

### 1. Preserve the existing numeric contract

All bounded widths (`I8` through `I128`, `U8` through `U128`, with `Int` an
alias for `I64`) follow ADR 0001, including its 2026-12-27 and 2026-12-28
amendments. Signed `MIN // -1` overflows; `MIN % -1` is the representable
value zero. Integer division truncates toward zero; `%` and `remainderBy`
keep the dividend's sign; `modBy` keeps the divisor's sign.

Strict mode changes which source programs are accepted. It does not rewrite
ordinary arithmetic into wrapping, saturating or checked arithmetic, change
operand evaluation order, or catch traps. Already checked operations keep
their current error tags and right-operand-first calling convention.

### 2. One operation inventory, with an explicit boundary

The front end classifies arithmetic by resolved builtin identity and numeric
representation, not by the spelling of an identifier. The same inventory
feeds the report and strict diagnostics:

| Operation | Possible failure | Explicit alternative |
| --- | --- | --- |
| Bounded integer `+`, `-`, `*` | Overflow (including unsigned underflow) | The operand width's `checkedAdd`, `checkedSub`, `checkedMul` |
| Integer `//` | Zero divisor; signed `MIN // -1` overflow | `checkedDiv` |
| Integer `%`, `remainderBy` | Zero divisor | `checkedRem` |
| Integer `modBy` | Zero divisor | Explicit checked modulus preserving the divisor's sign; `checkedRem` alone is not equivalent |
| Unary integer `-`, `negate` | Unrepresentable negation | Checked subtraction from a zero of the same width |
| Bounded integer shifts | Invalid count; left-shift overflow | `checkedShiftLeft`, `checkedShiftRight`, `checkedShiftRightZf` |
| Exact numeric conversions, including `toInt`, `fromInt`, `toFloat` | Out of range, fractional, non-finite or inexact input | The corresponding `checkedTo<T>` function |

Named builtin spellings that perform these operations, import aliases,
exposed names, pipelines and partial applications receive the same treatment.
A reference to a partial numeric builtin as a function value is a potential
operation too: `List.map` must not hide an unchecked conversion. A locally
defined function with a similar name is checked at its own body; it is not
mistaken for a builtin. Internal generated helpers and the implementations of
trusted checked primitives are not attributed to the caller as raw arithmetic.
Their arguments still are: `Int.checkedAdd (x * y) z` contains an unchecked
multiplication.

This inventory includes shifts and exact conversions because they already
have trapping and checked forms under #548. Leaving them out would make a
strict module unexpectedly retain those arithmetic traps.

For `Dec`, operations that can overflow or divide by zero are partial too;
the compiler must not classify them as safe merely because they are not
integers. Where no equivalent checked helper exists, strict mode reports the
unsupported operation and suggests an explicit `Result`-returning routine
whose body also passes the rule, or a supported numeric representation.
It must not invent a `Dec.checked*` API. A complete inventory of the pinned
builtins, including numeric methods such as absolute value and powers, is an
implementation acceptance requirement: a trapping numeric builtin is either
classified or conservatively rejected in strict code, never silently exempt.

Floating-point operations whose specified behavior returns a numeric value,
infinity or NaN without trapping are outside this trap policy. Strict mode is
not a finite-number, exact-real-arithmetic or business-validation guarantee.
Trapping conversions from floats are inside it. Generic `number` operations
which may instantiate to a partial representation remain potentially partial.
Unknown representation or builtin semantics is recorded as **unproven**, not
silently treated as floating-point arithmetic.

### 3. Report by source owner in every check

`punk check` reports the inventory for the checked project's source modules,
including tests. Each entry belongs to a named function, handler, test, or
top-level value. Nested lambdas retain their source location and enclosing
owner. A wrapper is reported at its definition; each call to it does not
produce a duplicate operation entry. This is a source inventory, not a
transitive effect or call-graph analysis.

Entries say which operation can fail, the concrete width when known, and
whether the operation is `unproven`, `proven-safe` or `checked`. The default
text report lists unproven sites under each owner and gives counts for all
three states. It identifies modules outside the inventory's scope so that
zero reported sites cannot be read as a whole-program guarantee.

For `punk check --json`, retain the existing top-level `file`, `errors`,
`warnings` and `problems` fields. Add an `arithmetic` object with
`version: 1`, the effective per-module policy, scope exclusions, and an
`owners` array. Each owner has `file`, `name`, `kind` and `operations`.
Every operation has `operation`, resolved `symbol` where applicable,
`numericType` (null when unknown), `state`, `risks`, `reason`, and the usual
1-based `line`, `column`, `endLine`, `endColumn` source span (byte columns,
exclusive end). Checked entries include the checked primitive's identity;
constant proofs include their reason. Sort by project-relative file path,
owner position and operation position, independently of module traversal.

Informational report entries are not warnings or errors and do not change
exit status. Existing check errors, warnings and JSON diagnostics retain their
current behavior. Strict violations are ordinary error entries in `problems`
as well as inventory entries; counts count the diagnostics once.

If parsing or resolution prevents a complete inventory, the report marks it
incomplete. Existing syntax/name errors remain primary; strict mode cannot
claim success on an incomplete module. No source operation is erased from the
report because an optimizer folds it away or an uncalled function contains it.

### 4. Opt in through the owning project's manifest

Accepted `punk.toml` syntax:

```toml
[arithmetic]
mode = "report"
strict-modules = ["Invoice", "Api.Checkout"]
```

`mode` is `"report"` (the default when the table is absent) or `"strict"`.
The latter covers every source module of that app or package, including tests
and top-level initializers. `strict-modules` adds strictness for exact,
resolved module identities within that project; it does not accept paths,
globs or dependency module names. A strict project cannot exempt a module.
Invalid modes, duplicate or unknown module identities and unknown keys are
manifest errors (P502), rather than silently ignored configuration.

Tests remain in strict scope so a test and the production code it exercises
use the same arithmetic policy; test failure on a trap does not verify explicit
failure handling. Tests that intentionally exercise raw traps belong in a
separate report-mode fixture project, rather than weakening a strict module.

In a workspace each member owns this setting in its own manifest. There is
no new workspace inheritance or dependency-policy override. A standalone file
without a manifest uses report mode. There is no CLI switch that weakens a
manifest's strict policy. Making strict the default in scaffolds is a separate
future decision; this proposal does not change `punk new` defaults.

Every source-checking entry point (`check`, `build`, `run`, `test`, and the
build used by deployment) enforces the same policy before producing or
executing code. Reports are check output; builds need only emit violations.
Incremental cache keys include policy and classifier version, so a cached
report-mode build cannot bypass strict mode.

Interactive `punk repl` evaluation ([ADR 0033](0033-punk-repl.md)) is outside
this decision's strict enforcement and does not carry a strict certificate.

### 5. Allow explicit results or small, checked proofs

Strict code may use checked primitives and handle their `Result` with a
match, propagate it with `try`, or return it to its caller. No new syntax or
error-effect type is introduced. Existing rules still check return types.
For example, the intended integer replacement for `subtotal + fee` is
`subtotal |> Int.checkedAdd fee`; `try` may propagate its failure where the
surrounding function returns a compatible `Result`.

`try` does not catch traps. `Ok (subtotal + fee)`, a `try` around a call that
uses raw arithmetic, or a function that happens to return `Result` is not a
checked primitive. Its own unproven arithmetic is still rejected when its
module is strict. Checked negation uses `0 |> Int.checkedSub value` (or the
matching width). A fix for `modBy` must preserve modulus semantics rather
than substitute remainder for negative operands.

The first proof engine evaluates numeric literals, resolved width bounds
and acyclic literal constant bindings with their known numeric representation.
It uses exact intermediate arithmetic and checks **every intermediate** against
the target operation's semantics. It never evaluates user code, host effects,
or an overflowing machine operation to decide safety. Exceeding bounded
analysis resources yields unproven, not permission. A negative literal at the
signed minimum must be distinguished from negating a computed minimum.

Thus `2 + 3` with a known integer width can pass, `I64.highest + 1` cannot,
and `I64.lowest % -1` can pass while `I64.lowest // -1` cannot. A safe final
value does not excuse an overflowing intermediate. Exact widening conversions
may also pass when the source representation's entire domain fits the target
under ADR 0001. No branch, input-taint or user-supplied range proofs
are accepted in the first version. Recognizing that `x % 2` is safe, or that a
branch excludes zero, can be a later reviewed extension of the proof engine;
no refinement type feature is implied by that extension.

### 6. Conservative classification without promoting the shadow checker

Use the source AST, resolved builtin identities and validated numeric
annotations/signatures to establish representation. A limited local analysis
may propagate those facts and evaluate the constants above. It must not infer
safety from a bare last name, an unvalidated annotation, or an unknown type.
When classification cannot establish enough, strict mode rejects the unproven
site and explains the missing information. Adding an explicit concrete
annotation can make a constant proof possible, but cannot make variable
arithmetic safe by itself.

Acceptance of this ADR authorizes this narrow arithmetic-policy classifier
and its diagnostics. It does **not** authorize using `infer.zig`'s shadow
results to accept/reject programs, displaying its type errors, changing
numeric dispatch or generating different Roc code. ADR 0021's checker gates
and ADR 0035's closed constraints remain unchanged. If the implementation
needs broader inferred-type authority, it must return for a separate decision
with the evidence ADR 0021 requires. A classifier that cannot meet the strict
contract must reject conservatively or stop for that decision, never silently
skip unsupported source forms.

### 7. Actionable diagnostics without unsafe automatic edits

Reserve **P107** for an unproven partial arithmetic operation in strict code.
Its message names the operation, source owner, possible failure, known width
and checked alternative. Unknown classification explains what is missing.
P107 participates in the existing check/build error and source mapping paths.

The diagnostic always gives a fix suggestion in prose. Its JSON `fix` remains
null when changing the expression to `Result` requires a choice about error
handling, representation, or a public signature. `punk fix` must not insert
`try`, discard errors or change modulus semantics automatically. Machine edits
are offered only when one semantics-preserving replacement is unambiguous
under the existing fix contract.

### 8. State what strictness covers

A strict module certifies the inventoried operations **in its own source**.
It may call a report-mode module or a package that traps, and its report must
list those dependency policy boundaries. Source packages are governed by their
own manifests; Roc packages, platform internals, foreign hosts and database
expressions executed by SQL/Mongo are outside the certificate. No attempt is
made to prove arbitrary callees total. A server handler with no local
unproven operation can still receive a 500 from one of those calls or from
memory limits, recursion or other traps.

This limitation must appear in the report and reference, not only in this
ADR. Projects wanting broader coverage must select strict mode for each owned
member and review dependencies. The runtime protection of ADR 0009 remains
necessary on every platform where it applies. This work changes neither
ambit's API nor anything in `roc-lang/roc`.

## Consequences

- Authors and agents can find arithmetic risks per function before enabling
  enforcement, then adopt strict mode one module at a time.
- Conservative rejection costs some convenient expressions, especially generic
  arithmetic and guarded ranges. The compiler must explain that limitation.
  In v1 a strict module effectively cannot implement generic numeric arithmetic
  such as `sum : List number -> number`: its operations remain unproven. The
  author must choose a concrete representation and checked operations, or keep
  that implementation in a report-mode module outside the strict certificate.
  Concretizing the type alone does not prove variable arithmetic safe. This is
  a real restriction for reusable packages, not just missing diagnostic polish.
- Handling overflow explicitly becomes part of API design. A mechanical
  rewrite cannot choose whether a caller should reject, retry or report it.
- The inventory is an additional maintained contract alongside numeric helpers.
  Adding a partial numeric builtin requires updating its classification.
- After acceptance, update the language reference (`llms.in.md` and generated
  `llms.txt`), numeric examples and applicable check-loop/endpoint/migration
  skills to prefer checked operations and show strict-clean code. Instructions
  support the enforced policy; they do not replace it.

## Implementation acceptance criteria

1. Inventory all pinned numeric builtins and golden-test each partial
   operation, every bounded signed/unsigned width, aliases and function values;
   cover generic/unknown types, `Dec`, floats, shifts and conversions explicitly.
2. Test constant proofs at both bounds, signed minimum division/remainder,
   zero divisors, intermediate overflow, unsigned underflow, exactness and
   exhausted analysis resources. Compare accepted constant results with the
   existing numeric implementation without changing its semantics.
3. Test project/module opt-in, invalid manifests, workspace member boundaries,
   dependency exclusions, test/initializer ownership and every execution path,
   including a cached report-mode build followed by strict mode.
4. Snapshot deterministic text and JSON, original `.punk` spans, incomplete
   inventories, existing exit statuses, P107 and conservative null fixes.
5. Prove aliasing, partial application, checked-call arguments and wrappers do
   not hide local partial operations; ordinary code with no strict setting
   retains its accepted behavior and generated code.
6. Update reference, examples, skills and release notes together. Keep the
   request trap/recovery tests unchanged and passing. Present any required
   expansion of checker authority as a separate proposal, not an implementation
   shortcut.
