#!/usr/bin/env python3
"""Tests the strict arithmetic mode (ADR 0036, #511) with the real compiler.

- Constants: for every integer width and operation, values at both edges.
  What the report calls proven safe is what doesn't trap by exact arithmetic
  in Python, and a strict program with all of it builds, runs and prints
  those numbers.
- Policy: strict modules, strict projects, tests, workspaces and packages,
  mistakes in punk.toml, and each command that compiles (check, build, run,
  test), also after a cached build in report mode.
- Report: its text and JSON, exit codes, and that it leaves the generated
  code alone.

Usage: python3 -I test/arithmetic.py zig-out/bin/punk [--update]
"""
import concurrent.futures
import json
import os
import subprocess
import sys
import tempfile

PUNK = os.path.abspath(sys.argv[1])
UPDATE = "--update" in sys.argv[2:]
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXPECTED = os.path.join(ROOT, "test", "fixtures", "arithmetic")
WIDTHS = [("I", 8), ("I", 16), ("I", 32), ("I", 64), ("I", 128), ("U", 8), ("U", 16), ("U", 32), ("U", 64), ("U", 128)]
failures = []


def fail(what, detail=""):
    failures.append(what)
    print(f"FAIL {what}\n{detail}")


def punk(folder, *args, env=None):
    done = subprocess.run([PUNK, *args], cwd=folder, capture_output=True, text=True, timeout=900, env={**os.environ, "NO_COLOR": "1", **(env or {})})
    return done.returncode, done.stdout, done.stderr


def write(folder, files):
    for name, text in files.items():
        path = os.path.join(folder, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)


# Constants

def trunc_div(x, y):
    q = abs(x) // abs(y)
    return -q if (x < 0) != (y < 0) else q


def shift_right_zf(x, n, bits):
    v = (x & ((1 << bits) - 1)) >> n
    return v - (1 << bits) if n == 0 and x < 0 else v


def constants():
    """(type of the result, type of the operands, expression, value or None)"""
    out = []
    for sign, bits in WIDTHS:
        t = f"{sign}{bits}"
        low = -(1 << (bits - 1)) if sign == "I" else 0
        high = (1 << (bits - 1)) - 1 if sign == "I" else (1 << bits) - 1
        values = [low, low + 1, 0, 1, 2, 7, high - 1, high] + ([-1, -7] if sign == "I" else [])
        fits = lambda v: v if low <= v <= high else None
        for x in values:
            for y in values:
                nonzero = y != 0
                out += [
                    (t, t, f"{x} + {par(y)}", fits(x + y)),
                    (t, t, f"{x} - {par(y)}", fits(x - y)),
                    (t, t, f"{x} * {par(y)}", fits(x * y)),
                    (t, t, f"{x} // {par(y)}", fits(trunc_div(x, y)) if nonzero else None),
                    (t, t, f"{x} % {par(y)}", x - y * trunc_div(x, y) if nonzero else None),
                    (t, t, f"modBy {par(y)} {par(x)}", x % y if nonzero else None),
                ]
            if sign == "I":
                out += [(t, t, f"{t}.negate {par(x)}", fits(-x)), (t, t, f"{t}.abs {par(x)}", fits(abs(x)))]
            for n in (0, 1, bits - 1, bits, 255):
                inside = n < bits
                out += [
                    (t, t, f"{t}.shiftLeft {n} {par(x)}", fits(x << n) if inside else None),
                    (t, t, f"{t}.shiftRight {n} {par(x)}", x >> n if inside else None),
                    (t, t, f"{t}.shiftRightZf {n} {par(x)}", shift_right_zf(x, n, bits) if inside else None),
                ]
            for s2, b2 in WIDTHS:
                lo2 = -(1 << (b2 - 1)) if s2 == "I" else 0
                hi2 = (1 << (b2 - 1)) - 1 if s2 == "I" else (1 << b2) - 1
                if (s2, b2) != (sign, bits):
                    out.append((f"{s2}{b2}", t, f"{t}.to{s2}{b2} {par(x)}", x if lo2 <= x <= hi2 else None))
            exact = int(float(x)) == x and abs(x) < 1 << 1000
            out.append(("F64", t, f"{t}.toF64 {par(x)}", float(x) if exact else None))
        out += [
            (t, t, f"{t}.highest - 1 + 1", high),
            (t, t, f"{t}.highest + 1 - 1", None),
            (t, t, f"{t}.lowest % 1", 0),
        ]
    return out


def par(v):
    return f"({v})" if v < 0 else str(v)


def check_constants():
    cases = constants()
    # A check of one big module per width is quicker than of one module.
    groups = {}
    for case in cases:
        groups.setdefault(case[1], []).append(case)
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        for t, found in zip(groups, pool.map(lambda item: check_width(*item), groups.items())):
            print(f"ok   constants of {t}: {found[0]} proven safe, {found[1]} refused" if found else f"FAIL constants of {t}")


def check_width(t, cases):
    with tempfile.TemporaryDirectory() as folder:
        header = 'app [main!] { Platform: platform "cli" }\n\nimport Platform.Stdout as Stdout\n\n'
        body = "".join(f"c{i} : {to}\nc{i} = {expr}\n\n" for i, (to, _, expr, _) in enumerate(cases))
        write(folder, {"all.punk": header + body + "main! _ = Stdout.line! \"\"\n"})
        # The compiler calculates the constants too, and stops at the ones
        # that trap: only the report counts here.
        _, out, err = punk(folder, "check", "--json", "all.punk")
        try:
            report = json.loads(out)["arithmetic"]
        except (ValueError, KeyError):
            return fail(f"report of the constants of {t}", out[-2000:] + err[-2000:])
        states = {o["name"]: o["operations"] for o in report["owners"]}
        for i, (_, _, expr, value) in enumerate(cases):
            ops = states.get(f"c{i}")
            safe = bool(ops) and all(op["state"] == "proven-safe" for op in ops)
            if not ops:
                return fail(f"{t}: `{expr}` is not in the report")
            if safe != (value is not None):
                return fail(f"{t}: `{expr}` is {value}, and the report says {ops}")
        safe = [c for c in cases if c[3] is not None]
        lines = "".join(f"s{i} : {to}\ns{i} = {expr}\n\n" for i, (to, _, expr, _) in enumerate(safe))
        shown = "".join(f"    Stdout.line! (Str.inspect s{i})\n" for i in range(len(safe)))
        write(folder, {
            "punk.toml": '[arithmetic]\nmode = "strict"\n',
            "safe.punk": header + lines + "main! _ =\n" + shown,
        })
        code, out, err = punk(folder, "run", "safe.punk")
        got = out.split("\n")[:-1]
        if code != 0 or len(got) != len(safe):
            return fail(f"the strict program with the constants of {t}", f"exit {code}, {len(got)} of {len(safe)} lines\n{err[-3000:]}")
        for line, (_, _, expr, value) in zip(got, safe):
            if float(line) != value if isinstance(value, float) else line != str(value):
                return fail(f"{t}: `{expr}` is {line}, not {value}")
        return len(safe), len(cases) - len(safe)


# Policy

MAIN = '''module Main exposing (main!)

import Invoice
import Platform.Stdout as Stdout


main! _ =
    Stdout.line! (String.fromInt (Invoice.total 1 2 + 1))
'''
INVOICE = '''module Invoice exposing (total)


total : Int -> Int -> Int
total subtotal fee =
    subtotal + fee


expect
    total 1 2 == 3
'''
CHECKED = '''module Invoice exposing (total)


total : Int -> Int -> Int
total subtotal fee =
    subtotal |> Int.checkedAdd fee |> Result.withDefault 0


expect
    total 1 2 == 1 + 2
'''
APP = '[app]\nname = "demo"\nplatform = "cli"\nmain = "src/Main.punk"\n'


def project(arithmetic, invoice=INVOICE, main=MAIN):
    return {"punk.toml": APP + arithmetic, "src/Main.punk": main, "src/Invoice.punk": invoice}


def expect(name, result, code, *parts, without=()):
    got, out, err = result
    text = out + err
    flat = " ".join(text.split())
    missing = [p for p in parts if p not in flat]
    extra = [p for p in without if p in flat]
    if got != code or missing or extra:
        fail(name, f"exit {got}, expected {code}; missing {missing}; not expected {extra}\n{text}")
    else:
        print(f"ok   {name}")


def check_policy():
    strict = '\n[arithmetic]\nmode = "strict"\n'
    module = '\n[arithmetic]\nstrict-modules = ["Invoice"]\n'
    refused = "P107: '+' on Int in 'total' can fail (overflow)"
    commands = [("check",), ("build",), ("run",), ("test",), ("check", "src/Invoice.punk"), ("build", "src/Main.punk"), ("test", "src/Invoice.punk"), ("run", "src/Main.punk")]
    with tempfile.TemporaryDirectory() as folder:
        write(folder, project('\n[arithmetic]\nmode = "report"\n'))
        for command in (("check",), ("build",), ("test",), ("run",)):
            expect(f"report mode: punk {' '.join(command)}", punk(folder, *command), 0, without=["P107"])
        # The same files, with everything of before in the caches.
        write(folder, project(module))
        for command in commands:
            expect(f"a strict module after a cached build: punk {' '.join(command)}", punk(folder, *command), 1, refused, without=["in 'main!' can fail"])
        write(folder, project(strict))
        expect("a strict project", punk(folder, "check", "--json"), 1, "P107: '+' on Int in 'main!' can fail", '"fix": null')
        write(folder, project(strict, invoice=CHECKED))
        expect("a strict project has a strict main module", punk(folder, "check"), 1, "P107: '+' on Int in 'main!' can fail")
        main = MAIN.replace(" + 1)", ")")
        write(folder, project(strict, invoice=CHECKED, main=main))
        for command in commands:
            expect(f"checked arithmetic in a strict project: punk {' '.join(command)}", punk(folder, *command), 0, without=["P107"])
        tested = CHECKED.replace("1 + 2", "I64.highest + total 1 2")
        write(folder, project(strict, invoice=tested, main=main))
        expect("tests are strict too", punk(folder, "test"), 1, "P107: '+' on Int in this test can fail")
        for name, text, message in [
            ("a mode that is not one", '\n[arithmetic]\nmode = "loose"\n', 'mode is "report" or "strict", not "loose"'),
            ("a key that is not one", "\n[arithmetic]\nstrict = true\n", "[arithmetic] has no 'strict'; it has mode and strict-modules"),
            ("a module twice", '\n[arithmetic]\nstrict-modules = ["Invoice", "Invoice"]\n', 'strict-modules has "Invoice" twice'),
            ("a module that is not there", '\n[arithmetic]\nstrict-modules = ["Invoce"]\n', 'strict-modules has "Invoce", but this project has no'),
            ("a path for a module", '\n[arithmetic]\nstrict-modules = ["src/Invoice.punk"]\n', '"src/Invoice.punk" is not the name of a module'),
        ]:
            write(folder, project(text))
            expect(f"P502: {name}", punk(folder, "check", "src/Main.punk"), 1, message)
            expect(f"P502 in a build: {name}", punk(folder, "build"), 1, message)
    check_workspace(strict)
    check_package()
    check_same_code(strict)


def check_workspace(strict):
    library = '[package]\nname = "sums"\nversion = "1.0.0"\nsource-dir = "src"\nexposes = ["Sums"]\n'
    sums = "module Sums exposing (add)\n\n\nadd : Int -> Int -> Int\nadd x y =\n    x + y\n"
    member = '[app]\nname = "tool"\nplatform = "cli"\nmain = "src/Main.punk"\n\n[packages]\nSums = "sums"\n'
    main = "module Main exposing (main!)\n\nimport Platform.Stdout as Stdout\nimport Sums.Sums as Sums\n\n\nmain! _ =\n    Stdout.line! (String.fromInt (Sums.add 1 2))\n"
    with tempfile.TemporaryDirectory() as folder:
        files = {
            "punk.toml": '[workspace]\npunk = "dev"\nmembers = ["apps/tool"]\n',
            "apps/tool/punk.toml": member + strict,
            "apps/tool/src/Main.punk": main,
            "libs/sums/punk.toml": library,
            "libs/sums/src/Sums.punk": sums,
        }
        write(folder, files)
        tool, sums_dir = os.path.join(folder, "apps/tool"), os.path.join(folder, "libs/sums")
        expect("a strict app with a library in report mode", punk(tool, "check"), 0, "package module Sums.Sums (report mode)", without=["P107"])
        expect("a library in report mode", punk(sums_dir, "check"), 0, "Arithmetic: 1 unproven", "src/Sums.punk function add")
        write(folder, {"apps/tool/punk.toml": member, "libs/sums/punk.toml": library + strict})
        expect("a strict library", punk(sums_dir, "check"), 1, "P107: '+' on Int in 'add'")
        expect("an app with a strict library", punk(tool, "check"), 1, "P107: '+' on Int in 'add'", "package module Sums.Sums (strict mode)")
        write(folder, {"punk.toml": files["punk.toml"] + strict, "libs/sums/punk.toml": library})
        expect("a workspace has no [arithmetic]", punk(tool, "check"), 1, "arithmetic")


def check_package():
    """A module of a folder, by its whole name."""
    with tempfile.TemporaryDirectory() as folder:
        write(folder, {
            "punk.toml": '[package]\nname = "sums"\nversion = "1.0.0"\nexposes = ["Total"]\n\n[arithmetic]\nstrict-modules = ["Api.Sums"]\n',
            "Api/Sums.punk": "module Api.Sums exposing (add)\n\n\nadd : Int -> Int -> Int\nadd x y =\n    x + y\n",
            "Total.punk": "module Total exposing (more)\n\nimport Api.Sums\n\n\nmore : Int -> Int\nmore x =\n    Api.Sums.add x 1 + 1\n",
        })
        punk(folder, "check", "--schema", "punk.toml")
        expect("a strict module of a folder", punk(folder, "check"), 1, "Api/Sums.punk (strict)", "P107: '+' on Int in 'add'", without=["Total.punk (strict)", "in 'more' can fail"])


def check_same_code(strict):
    """Strict mode changes which programs compile, not what they become."""
    main = MAIN.replace(" + 1)", ")")
    texts = []
    for policy in ("", strict):
        with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryDirectory() as dump:
            write(folder, project(policy, invoice=CHECKED, main=main))
            punk(folder, "check", env={"PUNK_DUMP_ROC": dump})
            texts.append(sorted(open(os.path.join(dump, f)).read().replace(folder, "") for f in os.listdir(dump)))
    if texts[0] and texts[0] == texts[1]:
        print("ok   the same code with and without strict mode")
    else:
        fail("the same code with and without strict mode", f"{len(texts[0])} and {len(texts[1])} files")


# Report

# A program with errors is written here and not kept as a file: other tests
# go through every .punk file of the repository.
INCOMPLETE = {
    "punk.toml": '[app]\nname = "incomplete"\nplatform = "cli"\nmain = "src/Main.punk"\n\n[arithmetic]\nmode = "strict"\n',
    "src/Broken.punk": "module Broken exposing (one)\n\n\none : Int\none =\n    (1 +\n",
    "src/Main.punk": "module Main exposing (main!)\n\nimport Broken\nimport Platform.Stdout as Stdout\n\n\nmain! _ =\n    Stdout.line! (String.fromInt (Broken.one + unknown))\n",
}


def check_report():
    kinds = os.path.join(EXPECTED, "kinds")
    check_snapshot("kinds", kinds)
    with tempfile.TemporaryDirectory() as folder:
        write(folder, INCOMPLETE)
        check_snapshot("incomplete", folder)


def check_snapshot(name, folder):
    for kind, args in (("txt", ("check",)), ("json", ("check", "--json"))):
        code, out, _ = punk(folder, *args)
        # Twice the same, byte for byte.
        if punk(folder, *args)[1] != out and kind == "json":
            fail(f"report {name}: not the same twice")
        if kind == "txt":
            # The lines after it are Roc's, with a time in them.
            out = out[: out.index(LAST) + len(LAST)] + "\n" if LAST in out else out
        out += f"exit {code}\n"
        path = os.path.join(EXPECTED, name, f"expected.{kind}")
        if UPDATE:
            with open(path, "w") as f:
                f.write(out)
        elif not os.path.exists(path) or open(path).read() != out:
            fail(f"report {name}.{kind} (python3 -I test/arithmetic.py zig-out/bin/punk --update writes it anew)", out)
            continue
        print(f"ok   report {name}.{kind}")


LAST = "memory and recursion can still fail."

check_report()
check_policy()
check_constants()
if failures:
    print(f"\n{len(failures)} failed")
    sys.exit(1)
print("\nall passed")
