# ADR 0001: Integer Overflow and Crash-Free Arithmetic Policy

- **Status**: Decided by [ADR 0009](0009-request-isolation.md) (was input for [#45](https://github.com/eelcoh/punk/issues/45), [#49](https://github.com/eelcoh/punk/issues/49), [#53](https://github.com/eelcoh/punk/issues/53))
- **Decision**: taken in [ADR 0009](0009-request-isolation.md) and amended on 2026-12-27 (below, [#534](https://github.com/eelcoh/punk/issues/534)): `+`, `-`, `*`, `//`, `%`, `modBy`, `remainderBy`, and `I64.lowest // -1` trap (ending only the request with a 500 on servers); `I64.lowest % -1` stays `0`.
- **Context**: Security model T4 (`docs/security.md`), Track 2 availability hardening

## Context

`punk-lang` promises that agent-written server applications are safe to expose to untrusted remote clients. Today, the weakest point in that promise is T4 (availability): compiled Roc code cannot unwind across FFI, so any runtime panic invokes `roc_crashed` and aborts the entire server process, dropping every other request in flight.

Three classes of numeric operations currently risk crashing on untrusted input:

1. **Division and remainder extremes** (`//`, `%`, `modBy`, `remainderBy`):
   - Division/remainder by zero already returns `0` (`src/punk/numbers.zig`).
   - Signed `MIN // -1` and `MIN % -1` are now also guarded polymorphically in `src/punk/numbers.zig` (`MIN // -1` saturates to `MAX`; `x % -1` returns `0`).
2. **Signed-to-unsigned wrap traps in helpers**:
   - `List.take`, `List.drop`, and `String.repeat` previously passed `n.to_u64_wrap()` directly to Roc builtins, allowing negative `Int` counts to wrap to `u64::MAX` and trigger OOM aborts. These are now guarded with `if n <= 0` (`src/punk/elm.zig`), and `packages/json` guards negative `indent` / `index`.
3. **Ordinary `+`, `-`, `*` on fixed-width integers (still open)**:
   - Roc traps on integer overflow for `+`, `-`, and `*`.
   - `src/punk/numbers.zig` cannot rewrite `+`, `-`, `*` to `plus_wrap` / `plus_saturated` in the translator alone because the translator runs before type checking and `+`, `-`, `*` are polymorphic across `Int`, `U64`, `Float`, and `Dec` (only integer types have `plus_wrap` / `plus_saturated`).

## Options for `+`, `-`, `*`

### Option A: Roc seam overflow policy in `eelcoh/roc` (`punkroc` branch)

Add a small, marked seam in `eelcoh/roc`'s codegen/interpreter for `.punk` builds (or integer ops in `Builtin.roc`) so default integer `+`, `-`, `*` never panic:

- **Sub-option A1 — Saturating default (`plus_saturated` / `minus_saturated` / `times_saturated`)**:
  - *Pros*: Keeps Elm syntax and polymorphism intact; never wraps a positive balance/limit to a huge negative number (much safer for security checks like `price * qty` or `offset + limit`); zero extra friction for agents; eliminates T4 arithmetic crashes completely.
  - *Cons*: Silent saturation can hide bugs in exact-math domains unless the author uses `Int.checked*` or `Dec`.
- **Sub-option A2 — Wrapping default (`plus_wrap` / `minus_wrap` / `times_wrap`)**:
  - *Pros*: Fastest hardware instructions; matches Go/Java/C# unsigned semantics.
  - *Cons*: Classic security bugs (`balance - withdraw` or `offset + count` wrapping across sign boundary).
- **Sub-option A3 — Request-local trap / unwinding**:
  - *Pros*: No silent precision loss.
  - *Cons*: Major compiler + runtime change across Roc's refcounting/memory model (high TCB complexity, risks leaks on unwind).

### Option B: Explicit checked arithmetic (`Int.checkedAdd` / `Sub` / `Mul` / `Div`) + lint rule

Keep Roc's trapping `+`, `-`, `*` for trusted/constant code, and add a punk rule forbidding raw `+`, `-`, `*` on request-derived integers (or requiring `Int.checked*`).

- *Pros*: Zero changes to `eelcoh/roc`; overflow is always explicit in the type (`Result Int Overflow`).
- *Cons*: Without taint/type info in the translator, either *all* `+`, `-`, `*` are banned (severe ergonomics hit for both humans and agents) or the rule is easy to bypass.

### Option C: Split operators (`+` for `Int` only, `+.` for `Float`)

Monomorphize `+`, `-`, `*` to `I64` so the translator can rewrite them to `I64.plus_saturated` / `I64.plus_wrap` without touching Roc.

- *Pros*: Purely in `src/punk/numbers.zig`; no `eelcoh/roc` change.
- *Cons*: Breaks polymorphism with `U8`/`U64`/`Float`/`Dec` (unlike Elm, where `+` works on both `Int` and `Float`, and unlike Roc).

## Recommendation

Adopt **Option A1 (saturating default for `+`, `-`, `*` via a minimal `eelcoh/roc` seam)** paired with:

1. **Explicit `Int.checkedAdd` / `checkedSub` / `checkedMul` / `checkedDiv`** (already implemented in `src/punk/numbers.zig`) and `Dec` for financial/exact calculations where saturation is unacceptable.
2. **Defense-in-depth host limits** (`#101`: per-request `roc-abi` memory cap and `Limits.request_body` enforcement) to bound non-arithmetic T4 vectors (`List.repeat`, large allocations).
3. **Conformance test vectors** (`#48`, `#49`) verifying `I64.lowest`, `I64.highest`, `0`, `-1`, and unsigned boundaries across both `punk` interpreter and compiled server builds.

## Next Steps

1. Measure agent ergonomics on `Int.checked*` vs. saturating defaults (#49).
2. Prototype the minimal saturating integer seam on `eelcoh/roc`'s `punkroc` branch and run `test/ci.sh` + golden tests to check impact on existing examples (notably `examples/aoc2024/` and `packages/json/`).
3. Update `docs/security.md` (T4 / Gap 4) once implemented and verified.

## Amendment (2026-12-27): division by zero and `MIN // -1` trap (#45, #534)

On 2026-12-27 Eelco decided (from the [#45](https://github.com/eelcoh/punk/issues/45) recommendation) that **arithmetic errors trap and never return a silent value**. This overrides the provisional `x // 0 == 0` and `MIN // -1 == MAX` behavior noted above and deliberately diverges from Elm:

- `//`, `%`, `modBy`, and `remainderBy` trap on a zero divisor; under [ADR 0009](0009-request-isolation.md), a trap in a server request ends only that request with a 500.
- `I64.lowest // -1` traps (overflow).
- `I64.lowest % -1` stays `0` (guarded before machine division, including under constant folding), because the remainder is representable.
- `//` truncates toward zero and `%` keeps the sign of the dividend (`-7 // 2 == -3`, `-7 % 3 == -1`); `modBy` and `remainderBy` keep their Elm sign rules.
- `+`, `-`, `*`, and negation keep trapping on overflow, with no implicit widening, wrapping, or saturation.
- Checked error tags stay composable: `Int.checkedAdd`, `checkedSub`, and `checkedMul` fail only with `Overflow`; `Int.checkedDiv` fails with `DivByZero | Overflow`; the new `Int.checkedRem` fails only with `DivByZero` (so `I64.lowest |> Int.checkedRem -1` returns `Ok 0`).
- Width-specific checked helpers, shifts, and checked conversions are a separate follow-up.

## Amendment (2026-12-28): all integer widths, shifts, and exact conversions (#548)

Applies the 2026-12-27 decision across every bounded integer width Roc exposes (`I8`, `I16`, `I32`, `I64`, `I128`, `U8`, `U16`, `U32`, `U64`, `U128`), plus `Int` (`I64`) and `Float` (`F64`) aliases, in `src/punk/numbers.zig` and `src/punk/elm.zig`:

- **Operators:** `+`, `-`, `*`, negation, `//`, and `%` trap on overflow / zero divisor / signed `MIN // -1` on every width. Signed `MIN % -1` stays `0` (guarded before machine division, both constant-folded and compiled).
- **Checked arithmetic (right operand first for pipelines):** `<W>.checkedAdd`, `checkedSub`, `checkedMul` return `Err Overflow`; `<W>.checkedDiv` returns `Err DivByZero` or `Err Overflow` (signed) / `Err DivByZero` (unsigned); `<W>.checkedRem` returns `Err DivByZero` (`MIN |> <W>.checkedRem -1` returns `Ok 0` for signed widths). Each width calls its own builtins directly; `U64` is never converted through `I64`.
- **Shifts (`U8` count first for pipelines):** `<W>.shiftLeft`, `<W>.checkedShiftLeft`, `<W>.shiftRight`, `<W>.checkedShiftRight`, `<W>.shiftRightZf`, `<W>.checkedShiftRightZf` (plus `Int.*` aliases). A count outside `0 .. bits - 1` fails with `Err OutOfRange` (checked) or traps (unchecked). Left shift overflow (checked via round-trip `shr_wrap` for signed, `shr_zf_wrap` for unsigned) fails with `Err Overflow` (checked) or traps (unchecked).
- **Exact, range-checked conversions:**
  - Integer ↔ integer: `<S>.to<T>` traps on out-of-range; `<S>.checkedTo<T>` returns `Result <T> (OutOfRange | ..others)`. Widening conversions of compatible sign stay infallible (`checkedTo<T>` wraps them in `Ok`).
  - Integer → float (`F64`, `F32`, `Int.toFloat` / `Int.checkedToFloat`): always exact for widths within the float's significand precision (`<= 53` bits for `F64`, `<= 24` for `F32`); wider integers round-trip through `to_<s>_try` and reject precision loss (`Err OutOfRange` or trap).
  - Float → integer (`F64`, `F32`, `Float.toInt` / `Float.checkedToInt`): rejects non-finite (`NaN`, `±Infinity`), out-of-range, and fractional values (via `is_finite`, `to_<t>_try`, and exact round-trip `<T>.to_<f>(v) == x`). Nothing truncates silently.
  - Top-level `toInt`, `fromInt`, and `toFloat` trap on out-of-range or inexact input instead of wrapping or rounding.

