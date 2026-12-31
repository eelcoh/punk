#!/usr/bin/env python3
"""Tests #548 across every exposed integer width, shifts, and exact conversions.

Builds one CLI binary in a temporary directory and exercises:
- overflow traps (+, -, *, signed unary -MIN), // 0, % 0, signed MIN // -1,
  and signed MIN % -1 == 0 for every width (I8..I128, U8..U128);
- checkedAdd/Sub/Mul/Div/Rem for every width, checking that runtime (parsed
  from CLI args) and constant-folded (literal) evaluation agree;
- shifts at both edges (0, bits - 1) and one past (bits), plus left-shift
  overflow edge (checked and trapping);
- exact range-checked conversions between widths, int <-> F64/F32, Int/Float
  aliases, and top-level toInt/fromInt/toFloat (edges and one past each edge).

Usage: python3 -I test/int-widths.py zig-out/bin/punk
"""
import os
import subprocess
import sys
import tempfile

INT_WIDTHS = [
    ("I8", True, 8, "-128", "127"),
    ("I16", True, 16, "-32768", "32767"),
    ("I32", True, 32, "-2147483648", "2147483647"),
    ("I64", True, 64, "-9223372036854775808", "9223372036854775807"),
    ("I128", True, 128, "-170141183460469231731687303715884105728", "170141183460469231731687303715884105727"),
    ("U8", False, 8, "0", "255"),
    ("U16", False, 16, "0", "65535"),
    ("U32", False, 32, "0", "4294967295"),
    ("U64", False, 64, "0", "18446744073709551615"),
    ("U128", False, 128, "0", "340282366920938463463374607431768211455"),
]


def parse_fn(mod):
    zero = "0.0" if mod.startswith("F") else "0"
    return (
        f"parse{mod} s =\n"
        f"    case {mod}.fromStr s of\n"
        f"        Just v -> v\n"
        f"        Nothing -> {zero}\n"
    )


def generate_source():
    lines = [
        'app [main!] { Platform: platform "cli" }',
        "",
        "import Platform.Stdout as Stdout",
        "",
        "",
    ]
    for mod, *_ in INT_WIDTHS:
        lines.append(parse_fn(mod))
        lines.append("")
    lines.extend([
        parse_fn("F32"),
        "",
        parse_fn("F64"),
        "",
        "showOk r =",
        "    case r of",
        "        Ok v -> \"Ok ${Str.inspect v}\"",
        "        Err Overflow -> \"Err Overflow\"",
        "        Err DivByZero -> \"Err DivByZero\"",
        "        Err OutOfRange -> \"Err OutOfRange\"",
        "",
        "",
        "checkEq label got want =",
        "    if got == want then",
        "        \"\"",
        "    else",
        "        \"FAIL ${label}: got=${got} want=${want}\\n\"",
        "",
        "",
        "main! args =",
        "    case args of",
        "        [name, a, b] ->",
        "            dispatch! name a b",
        "",
        "        [\"folded\"] ->",
        "            Stdout.line! foldedChecks",
        "",
        "        _ ->",
        "            Stdout.line! \"usage\"",
        "",
        "",
        "foldedChecks =",
        "    String.concat",
        "        [",
    ])

    folded = []
    for mod, signed, bits, lo, hi in INT_WIDTHS:
        folded.append(f'checkEq "{mod}.folded.add_ovf" (Str.inspect ({hi} |> {mod}.checkedAdd 1)) "Err(Overflow)"')
        folded.append(f'checkEq "{mod}.folded.sub_ovf" (Str.inspect ({lo} |> {mod}.checkedSub 1)) "Err(Overflow)"')
        mul_a = str(1 << (bits - 2)) if signed else str(1 << (bits - 1))
        folded.append(f'checkEq "{mod}.folded.mul_ovf" (Str.inspect ({mul_a} |> {mod}.checkedMul 2)) "Err(Overflow)"')
        folded.append(f'checkEq "{mod}.folded.div0" (Str.inspect ({hi} |> {mod}.checkedDiv 0)) "Err(DivByZero)"')
        folded.append(f'checkEq "{mod}.folded.rem0" (Str.inspect ({hi} |> {mod}.checkedRem 0)) "Err(DivByZero)"')
        if signed:
            folded.append(f'checkEq "{mod}.folded.div_min" (Str.inspect ({lo} |> {mod}.checkedDiv -1)) "Err(Overflow)"')
            folded.append(f'checkEq "{mod}.folded.rem_min" (Str.inspect ({lo} |> {mod}.checkedRem -1)) "Ok(0)"')
            folded.append(f'checkEq "{mod}.folded.op_rem_min" ({mod}.toStr ({lo} % -1)) "0"')
        else:
            folded.append(f'checkEq "{mod}.folded.hi_ok" (Str.inspect (({hi} - 1) |> {mod}.checkedAdd 1)) "Ok({hi})"')
        folded.append(f'checkEq "{mod}.folded.shl_0" (Str.inspect (1 |> {mod}.checkedShiftLeft 0)) "Ok(1)"')
        folded.append(f'checkEq "{mod}.folded.shl_bad" (Str.inspect (0 |> {mod}.checkedShiftLeft {bits})) "Err(OutOfRange)"')
        shl_max_ok = bits - 2 if signed else bits - 1
        folded.append(f'checkEq "{mod}.folded.shl_ovf" (Str.inspect (1 |> {mod}.checkedShiftLeft {shl_max_ok + 1 if signed else bits - 1})) "{"Err(Overflow)" if signed else f"Ok({1 << (bits - 1)})"}"')
        if not signed:
            folded.append(f'checkEq "{mod}.folded.shl_ovf_u" (Str.inspect (2 |> {mod}.checkedShiftLeft {bits - 1})) "Err(Overflow)"')
        folded.append(f'checkEq "{mod}.folded.shr_bad" (Str.inspect (0 |> {mod}.checkedShiftRight {bits})) "Err(OutOfRange)"')
        folded.append(f'checkEq "{mod}.folded.shrzf_bad" (Str.inspect (0 |> {mod}.checkedShiftRightZf {bits})) "Err(OutOfRange)"')

    # Conversion folded checks
    folded.extend([
        'checkEq "conv.U64_I64_ok" (Str.inspect (U64.checkedToI64 9223372036854775807)) "Ok(9223372036854775807)"',
        'checkEq "conv.U64_I64_err" (Str.inspect (U64.checkedToI64 9223372036854775808)) "Err(OutOfRange)"',
        'checkEq "conv.I64_U64_ok" (Str.inspect (I64.checkedToU64 0)) "Ok(0)"',
        'checkEq "conv.I64_U64_err" (Str.inspect (I64.checkedToU64 -1)) "Err(OutOfRange)"',
        'checkEq "conv.I64_F64_ok" (Str.inspect (I64.checkedToF64 9007199254740992)) "Ok(9007199254740992)"',
        'checkEq "conv.I64_F64_err" (Str.inspect (I64.checkedToF64 9007199254740993)) "Err(OutOfRange)"',
        'checkEq "conv.I32_F32_ok" (Str.inspect (I32.checkedToF32 16777216)) "Ok(16777216)"',
        'checkEq "conv.I32_F32_err" (Str.inspect (I32.checkedToF32 16777217)) "Err(OutOfRange)"',
        'checkEq "conv.F64_I64_ok" (Str.inspect (F64.checkedToI64 -42.0)) "Ok(-42)"',
        'checkEq "conv.F64_I64_neg0" (Str.inspect (F64.checkedToI64 -0.0)) "Ok(0)"',
        'checkEq "conv.F64_I64_frac" (Str.inspect (F64.checkedToI64 1.5)) "Err(OutOfRange)"',
        'checkEq "conv.F64_I64_nan" (Str.inspect (F64.checkedToI64 F64.nan)) "Err(OutOfRange)"',
        'checkEq "conv.F64_I64_inf" (Str.inspect (F64.checkedToI64 F64.infinity)) "Err(OutOfRange)"',
        'checkEq "conv.F64_I64_ninf" (Str.inspect (F64.checkedToI64 (-F64.infinity))) "Err(OutOfRange)"',
        'checkEq "conv.Float_Int_ok" (Str.inspect (Float.checkedToInt 7.0)) "Ok(7)"',
        'checkEq "conv.Float_Int_frac" (Str.inspect (Float.checkedToInt 1.5)) "Err(OutOfRange)"',
        'checkEq "conv.I8_to_I128" (I128.toStr (I8.toI128 -128)) "-128"',
        'checkEq "conv.U64_to_I128" (I128.toStr (U64.toI128 U64.highest)) "18446744073709551615"',
        'checkEq "conv.toInt_ok" (String.fromInt (toInt 42)) "42"',
        'checkEq "conv.fromInt_ok" (U64.toStr (fromInt 42)) "42"',
        'checkEq "conv.toFloat_ok" (F64.toStr (toFloat 9007199254740992)) "9007199254740992"',
    ])

    for i, expr in enumerate(folded):
        sep = "," if i < len(folded) - 1 else ""
        lines.append(f"        {expr}{sep}")
    lines.extend(["        ]", "", "", "dispatch! name a b =", "    case name of"])

    # Per-width runtime dispatch arms
    for mod, signed, bits, lo, hi in INT_WIDTHS:
        lines.extend([
            f'        "{mod}.add" -> Stdout.line! ({mod}.toStr (parse{mod} a + parse{mod} b))',
            f'        "{mod}.sub" -> Stdout.line! ({mod}.toStr (parse{mod} a - parse{mod} b))',
            f'        "{mod}.mul" -> Stdout.line! ({mod}.toStr (parse{mod} a * parse{mod} b))',
            f'        "{mod}.div" -> Stdout.line! ({mod}.toStr (parse{mod} a // parse{mod} b))',
            f'        "{mod}.rem" -> Stdout.line! ({mod}.toStr (parse{mod} a % parse{mod} b))',
            f'        "{mod}.cadd" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedAdd (parse{mod} b)))',
            f'        "{mod}.csub" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedSub (parse{mod} b)))',
            f'        "{mod}.cmul" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedMul (parse{mod} b)))',
            f'        "{mod}.cdiv" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedDiv (parse{mod} b)))',
            f'        "{mod}.crem" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedRem (parse{mod} b)))',
            f'        "{mod}.shl" -> Stdout.line! ({mod}.toStr (parse{mod} a |> {mod}.shiftLeft (parseU8 b)))',
            f'        "{mod}.cshl" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedShiftLeft (parseU8 b)))',
            f'        "{mod}.shr" -> Stdout.line! ({mod}.toStr (parse{mod} a |> {mod}.shiftRight (parseU8 b)))',
            f'        "{mod}.cshr" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedShiftRight (parseU8 b)))',
            f'        "{mod}.shrzf" -> Stdout.line! ({mod}.toStr (parse{mod} a |> {mod}.shiftRightZf (parseU8 b)))',
            f'        "{mod}.cshrzf" -> Stdout.line! (showOk (parse{mod} a |> {mod}.checkedShiftRightZf (parseU8 b)))',
        ])
        if signed:
            lines.append(f'        "{mod}.neg" -> Stdout.line! ({mod}.toStr (-(parse{mod} a)))')

    # Conversion runtime dispatch arms
    lines.extend([
        '        "U64.toI64" -> Stdout.line! (I64.toStr (U64.toI64 (parseU64 a)))',
        '        "U64.ctoI64" -> Stdout.line! (showOk (U64.checkedToI64 (parseU64 a)))',
        '        "I64.toU64" -> Stdout.line! (U64.toStr (I64.toU64 (parseI64 a)))',
        '        "I64.ctoU64" -> Stdout.line! (showOk (I64.checkedToU64 (parseI64 a)))',
        '        "I8.toU8" -> Stdout.line! (U8.toStr (I8.toU8 (parseI8 a)))',
        '        "U8.toI8" -> Stdout.line! (I8.toStr (U8.toI8 (parseU8 a)))',
        '        "I128.toI64" -> Stdout.line! (I64.toStr (I128.toI64 (parseI128 a)))',
        '        "U128.toU64" -> Stdout.line! (U64.toStr (U128.toU64 (parseU128 a)))',
        '        "I64.toF64" -> Stdout.line! (F64.toStr (I64.toF64 (parseI64 a)))',
        '        "I64.ctoF64" -> Stdout.line! (showOk (I64.checkedToF64 (parseI64 a)))',
        '        "U64.toF64" -> Stdout.line! (F64.toStr (U64.toF64 (parseU64 a)))',
        '        "U64.ctoF64" -> Stdout.line! (showOk (U64.checkedToF64 (parseU64 a)))',
        '        "I128.toF64" -> Stdout.line! (F64.toStr (I128.toF64 (parseI128 a)))',
        '        "U128.toF64" -> Stdout.line! (F64.toStr (U128.toF64 (parseU128 a)))',
        '        "I32.toF32" -> Stdout.line! (F32.toStr (I32.toF32 (parseI32 a)))',
        '        "I32.ctoF32" -> Stdout.line! (showOk (I32.checkedToF32 (parseI32 a)))',
        '        "F64.toI64" -> Stdout.line! (I64.toStr (F64.toI64 (parseF64 a)))',
        '        "F64.ctoI64" -> Stdout.line! (showOk (F64.checkedToI64 (parseF64 a)))',
        '        "F64.toU64" -> Stdout.line! (U64.toStr (F64.toU64 (parseF64 a)))',
        '        "F64.toI8" -> Stdout.line! (I8.toStr (F64.toI8 (parseF64 a)))',
        '        "F32.toI32" -> Stdout.line! (I32.toStr (F32.toI32 (parseF32 a)))',
        '        "Float.toInt" -> Stdout.line! (String.fromInt (Float.toInt (parseF64 a)))',
        '        "Float.ctoInt" -> Stdout.line! (showOk (Float.checkedToInt (parseF64 a)))',
        '        "F64.nan.toI64" -> Stdout.line! (I64.toStr (F64.toI64 F64.nan))',
        '        "F64.inf.toI64" -> Stdout.line! (I64.toStr (F64.toI64 F64.infinity))',
        '        "F64.ninf.toI64" -> Stdout.line! (I64.toStr (F64.toI64 (-F64.infinity)))',
        '        "toInt" -> Stdout.line! (String.fromInt (toInt (parseU64 a)))',
        '        "fromInt" -> Stdout.line! (U64.toStr (fromInt (parseI64 a)))',
        '        "toFloat" -> Stdout.line! (F64.toStr (toFloat (parseI64 a)))',
        '        "Int.shl" -> Stdout.line! (String.fromInt (parseI64 a |> Int.shiftLeft (parseU8 b)))',
        '        "Int.cshl" -> Stdout.line! (showOk (parseI64 a |> Int.checkedShiftLeft (parseU8 b)))',
        '        _ -> Stdout.line! "unknown case"',
        "",
    ])
    return "\n".join(lines)


def main():
    punk = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/punk")
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "widths.punk")
        with open(src, "w") as f:
            f.write(generate_source())
        build = subprocess.run([punk, "build", src], cwd=d, capture_output=True, text=True)
        if build.returncode != 0:
            print("BUILD FAILED:")
            print(build.stdout)
            print(build.stderr)
            return 1
        exe = os.path.join(d, "build", "widths")
        if not os.path.exists(exe):
            # Fallback if punk places binary beside source
            for root, _, files in os.walk(d):
                for fn in files:
                    p = os.path.join(root, fn)
                    if fn == "widths" and os.access(p, os.X_OK):
                        exe = p

        failures = 0

        def expect_ok(args, want):
            nonlocal failures
            r = subprocess.run([exe, *args], capture_output=True, text=True, timeout=10)
            got = r.stdout.strip()
            if r.returncode != 0 or got != want:
                print(f"FAIL ok {args}: rc={r.returncode} got={got!r} want={want!r} err={r.stderr.strip()!r}")
                failures += 1

        def expect_trap(args):
            nonlocal failures
            r = subprocess.run([exe, *args], capture_output=True, text=True, timeout=10)
            if r.returncode == 0:
                print(f"FAIL trap {args}: exited 0 with stdout={r.stdout!r}")
                failures += 1

        # 1. Constant-folded checks
        expect_ok(["folded"], "")

        # 2. Per-width runtime traps and checked helpers
        for mod, signed, bits, lo, hi in INT_WIDTHS:
            expect_trap([f"{mod}.add", hi, "1"])
            expect_trap([f"{mod}.sub", lo, "1"])
            mul_a = str(1 << (bits - 2)) if signed else str(1 << (bits - 1))
            expect_trap([f"{mod}.mul", mul_a, "2"])
            expect_trap([f"{mod}.div", "1", "0"])
            expect_trap([f"{mod}.rem", "1", "0"])
            if signed:
                expect_trap([f"{mod}.neg", lo, "0"])
                expect_trap([f"{mod}.div", lo, "-1"])
                expect_ok([f"{mod}.rem", lo, "-1"], "0")
                expect_ok([f"{mod}.cdiv", lo, "-1"], "Err Overflow")
                expect_ok([f"{mod}.crem", lo, "-1"], "Ok 0")
            else:
                expect_ok([f"{mod}.add", str((1 << bits) - 2), "1"], hi)
                expect_ok([f"{mod}.cadd", str((1 << bits) - 2), "1"], f"Ok {hi}")

            expect_ok([f"{mod}.cadd", hi, "1"], "Err Overflow")
            expect_ok([f"{mod}.csub", lo, "1"], "Err Overflow")
            expect_ok([f"{mod}.cmul", mul_a, "2"], "Err Overflow")
            expect_ok([f"{mod}.cdiv", hi, "0"], "Err DivByZero")
            expect_ok([f"{mod}.crem", hi, "0"], "Err DivByZero")

            # Shifts: edges 0, bits-1, and one past (bits)
            expect_ok([f"{mod}.shl", "1", "0"], "1")
            expect_ok([f"{mod}.cshl", "1", "0"], "Ok 1")
            expect_trap([f"{mod}.shl", "0", str(bits)])
            expect_ok([f"{mod}.cshl", "0", str(bits)], "Err OutOfRange")
            expect_trap([f"{mod}.shr", "0", str(bits)])
            expect_ok([f"{mod}.cshr", "0", str(bits)], "Err OutOfRange")
            expect_trap([f"{mod}.shrzf", "0", str(bits)])
            expect_ok([f"{mod}.cshrzf", "0", str(bits)], "Err OutOfRange")

            if signed:
                expect_ok([f"{mod}.shl", "1", str(bits - 2)], str(1 << (bits - 2)))
                expect_trap([f"{mod}.shl", "1", str(bits - 1)])
                expect_ok([f"{mod}.cshl", "1", str(bits - 1)], "Err Overflow")
                expect_ok([f"{mod}.shr", lo, str(bits - 1)], "-1")
                expect_ok([f"{mod}.shrzf", lo, str(bits - 1)], "1")
            else:
                expect_ok([f"{mod}.shl", "1", str(bits - 1)], str(1 << (bits - 1)))
                expect_trap([f"{mod}.shl", "2", str(bits - 1)])
                expect_ok([f"{mod}.cshl", "2", str(bits - 1)], "Err Overflow")
                expect_ok([f"{mod}.shr", hi, str(bits - 1)], "1")
                expect_ok([f"{mod}.shrzf", hi, str(bits - 1)], "1")

        # 3. Conversions: edges and one past
        expect_ok(["U64.toI64", "9223372036854775807", "0"], "9223372036854775807")
        expect_trap(["U64.toI64", "9223372036854775808", "0"])
        expect_ok(["U64.ctoI64", "9223372036854775808", "0"], "Err OutOfRange")
        expect_ok(["I64.toU64", "0", "0"], "0")
        expect_trap(["I64.toU64", "-1", "0"])
        expect_ok(["I64.ctoU64", "-1", "0"], "Err OutOfRange")
        expect_trap(["I8.toU8", "-1", "0"])
        expect_trap(["U8.toI8", "128", "0"])
        expect_trap(["I128.toI64", "9223372036854775808", "0"])
        expect_trap(["U128.toU64", "18446744073709551616", "0"])

        expect_ok(["I64.toF64", "9007199254740992", "0"], "9007199254740992")
        expect_trap(["I64.toF64", "9007199254740993", "0"])
        expect_ok(["I64.ctoF64", "9007199254740993", "0"], "Err OutOfRange")
        expect_trap(["U64.toF64", "9007199254740993", "0"])
        expect_ok(["U64.ctoF64", "18446744073709551615", "0"], "Err OutOfRange")
        expect_trap(["I128.toF64", "9007199254740993", "0"])
        expect_trap(["U128.toF64", "9007199254740993", "0"])
        expect_ok(["I32.toF32", "16777216", "0"], "16777216")
        expect_trap(["I32.toF32", "16777217", "0"])
        expect_ok(["I32.ctoF32", "16777217", "0"], "Err OutOfRange")

        expect_ok(["F64.toI64", "-9223372036854775808.0", "0"], "-9223372036854775808")
        expect_ok(["F64.toI64", "-0.0", "0"], "0")
        expect_trap(["F64.toI64", "1.5", "0"])
        expect_ok(["F64.ctoI64", "1.5", "0"], "Err OutOfRange")
        expect_ok(["F64.toU64", "18446744073709549568.0", "0"], "18446744073709549568")
        expect_trap(["F64.toI8", "128.0", "0"])
        expect_trap(["F32.toI32", "1.5", "0"])
        expect_trap(["Float.toInt", "1.5", "0"])
        expect_ok(["Float.ctoInt", "1.5", "0"], "Err OutOfRange")
        expect_trap(["F64.nan.toI64", "0", "0"])
        expect_trap(["F64.inf.toI64", "0", "0"])
        expect_trap(["F64.ninf.toI64", "0", "0"])

        expect_ok(["toInt", "42", "0"], "42")
        expect_trap(["toInt", "9223372036854775808", "0"])
        expect_ok(["fromInt", "42", "0"], "42")
        expect_trap(["fromInt", "-1", "0"])
        expect_ok(["toFloat", "9007199254740992", "0"], "9007199254740992")
        expect_trap(["toFloat", "9007199254740993", "0"])
        expect_ok(["Int.shl", "1", "62"], "4611686018427387904")
        expect_trap(["Int.shl", "1", "63"])
        expect_ok(["Int.cshl", "1", "63"], "Err Overflow")

        if failures:
            print(f"int-widths: {failures} failure(s)")
            return 1
        print("ok   int-widths (10 widths, folded + runtime, shifts, exact conversions)")
        return 0


if __name__ == "__main__":
    sys.exit(main())
