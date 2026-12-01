#!/usr/bin/env python3
"""Differential fuzzing of the json package (packages/json) against Python's
json module, which follows RFC 8259 strictly once NaN and Infinity are
refused.

    python3 test/fuzz/fuzz_json.py [--cases N] [--seed S] [--punk zig-out/bin/punk]

Generates JSON texts (random values with random spacing, mutations of those,
nesting around the limit of 128 levels, and a list of known hard cases), runs
them through test/fuzz/json/Fuzz.punk in batches, and checks for each:

- the program doesn't crash on it;
- `Value.parse` accepts exactly the texts Python accepts (except for the
  differences below), and gives the same value;
- encoding a parsed value and parsing that again gives the same value;
- `D.int` gives the number for an integer that fits in an Int and an error
  for a fraction, a number beyond an Int and anything that is not a number
  (a whole number written with an exponent, `1e2`, may be either: Roc's
  `I64.fromStr` reads `1e2` but not `1.0`); `D.float` and `D.dec` an error
  for what is not a number.

Known differences, which are choices and not bugs: punk refuses nesting
deeper than 128 levels (Python goes on), and a `\\u` escape of half a
surrogate pair (`"\\ud800"`), which can't be in a `Str` (Python makes a
string that isn't valid UTF-8).

Exits with 1 when a case fails, after printing it (as text and in hex).
"""

import argparse
import json
import os
import random
import subprocess
import sys
from decimal import Decimal

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PROGRAM = os.path.join(HERE, "json", "Fuzz.punk")
MAX_DEPTH = 128

HARD = [
    "", " ", "null", "true", "false", "nul", "tru", "0", "-0", "-", "01", "1.", ".5", "1e", "1e+",
    "1E-2", "-1.5e300", "1e400", "-1e-400", "9223372036854775807", "9223372036854775808",
    "-9223372036854775808", "-9223372036854775809", "123456789012345678901234567890",
    "0.000000000000000000000000001", "\"\"", "\"\\\"\"", "\"\\/\"", "\"\\b\\f\\n\\r\\t\"",
    "\"\\u0000\"", "\"\\u00e9\"", "\"\\uD83D\\uDE00\"", "\"\\uDE00\\uD83D\"", "\"\\ud800\"",
    "\"\\u12\"", "\"\\x41\"", "\"\t\"", "\"\x01\"", "\"\x7f\"", "\"é\"", "\"😀\"", "[]", "[ ]", "{}",
    "{ }", "[1,]", "[,1]", "[1 2]", "{\"a\":1,}", "{\"a\" 1}", "{a:1}", "{\"a\":1,\"a\":2}",
    "[1]x", " [1] ", "\ufeff[1]", "[1]\n", "\t\r\n[\t\r\n1\t\r\n]\t\r\n", "\f[1]", "NaN",
    "Infinity", "-Infinity", "[\"a\"\"b\"]", "\"abc", "[", "{", "]", "}", "{\"a\":}", "[true,false,null]",
    "0e0", "0E+0", "-0.0e-0", "1.0", "100", "1e2", "2.5", "[-]", "+1", "0x10", "1_000",
]

PIECES = [
    ",", ":", "[", "]", "{", "}", "\"", "\\", "\\u", "\\uD83D\\uDE00", "\\ud800", "-", "+", ".", "e",
    "E", "0", "9", "true", "false", "null", "NaN", " ", "\n", "\t", "\x00", "\x01", "\x7f", "\xc3",
    "\xff", "é", "😀",
]


def random_string(r):
    out = []
    for _ in range(r.randrange(0, 8)):
        k = r.randrange(10)
        if k < 5:
            out.append(chr(r.randrange(0x20, 0x7F)))
        elif k < 7:
            out.append(r.choice(["é", "ß", "€", "😀", "中", "\u2028", "\u00a0"]))
        else:
            out.append(chr(r.randrange(0, 0x20)))
    return "".join(out)


def random_number(r):
    k = r.randrange(8)
    if k == 0:
        return str(r.randrange(-10, 10))
    if k == 1:
        return str(r.randrange(-(2**64), 2**64))
    if k == 2:
        return str(r.choice([2**63 - 1, 2**63, -(2**63), -(2**63) - 1]))
    sign = r.choice(["", "-"])
    whole = r.choice(["0", str(r.randrange(1, 10**r.randrange(1, 20)))])
    frac = r.choice(["", "." + str(r.randrange(10**r.randrange(1, 20)))])
    exp = r.choice(["", "e", "E"])
    if exp:
        exp += r.choice(["", "+", "-"]) + str(r.randrange(0, 400))
    text = sign + whole + frac + exp
    if text in ("0", "-0") or not (frac or exp):
        return sign + whole
    return text


def random_value(r, depth=0):
    k = r.randrange(9 if depth < 5 else 6)
    if k == 0:
        return None
    if k == 1:
        return r.random() < 0.5
    if k in (2, 3):
        return ("num", random_number(r))
    if k in (4, 5):
        return random_string(r)
    if k in (6, 7):
        return [random_value(r, depth + 1) for _ in range(r.randrange(0, 5))]
    return {random_string(r): random_value(r, depth + 1) for _ in range(r.randrange(0, 5))}


def space(r):
    return r.choice(["", "", "", " ", "\n", "\t", "\r\n", "  "])


def write(r, v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, tuple):
        return v[1]
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=r.random() < 0.3)
    if isinstance(v, list):
        inner = ("," + space(r)).join(space(r) + write(r, x) + space(r) for x in v)
        return "[" + inner + space(r) + "]"
    parts = [space(r) + json.dumps(k) + space(r) + ":" + space(r) + write(r, x) + space(r) for k, x in v.items()]
    return "{" + ",".join(parts) + space(r) + "}"


def mutate(r, b):
    for _ in range(r.randrange(1, 4)):
        at = r.randrange(len(b) + 1)
        k = r.randrange(5)
        if k == 0 and b:
            b = b[:at] + b[at + r.randrange(1, 4):]
        elif k == 1:
            b = b[:at] + PIECES[r.randrange(len(PIECES))].encode("utf-8", "surrogateescape") + b[at:]
        elif k == 2 and at < len(b):
            b = b[:at] + bytes([r.randrange(256)]) + b[at + 1:]
        elif k == 3:
            b = b[:at]
        else:
            piece = b[at:at + r.randrange(1, 20)]
            b = b[:at] + piece + b[at:]
    return b


def nested(r):
    n = r.randrange(MAX_DEPTH - 3, MAX_DEPTH + 4)
    if r.random() < 0.5:
        return ("[" * n + "1" + "]" * n).encode()
    return ("{\"a\":" * n + "1" + "}" * n).encode()


def cases(seed, count):
    r = random.Random(seed)
    out = [h.encode("utf-8") for h in HARD]
    while len(out) < count:
        k = r.random()
        if k < 0.4:
            out.append(write(r, random_value(r)).encode())
        elif k < 0.9:
            out.append(mutate(r, write(r, random_value(r)).encode()))
        else:
            out.append(nested(r))
    return out[:max(count, len(HARD))]


class Refused(Exception):
    pass


def refuse(_):
    raise Refused()


class Obj(list):
    """A JSON object: its (key, value) pairs, in order."""


def py_parse(text):
    return json.loads(text, parse_constant=refuse, parse_float=Decimal, object_pairs_hook=Obj)


def depth_of(v):
    if isinstance(v, Obj):
        return 1 + max((depth_of(x) for _, x in v), default=0)
    if isinstance(v, list):
        return 1 + max((depth_of(x) for x in v), default=0)
    return 0


def has_lone_surrogate(v):
    if isinstance(v, str):
        return any(0xD800 <= ord(c) <= 0xDFFF for c in v)
    if isinstance(v, Obj):
        return any(has_lone_surrogate(k) or has_lone_surrogate(x) for k, x in v)
    if isinstance(v, list):
        return any(has_lone_surrogate(x) for x in v)
    return False


def same(a, b):
    """Equal values, numbers by their value, keys and order as written."""
    if isinstance(a, bool) or isinstance(b, bool) or a is None or b is None:
        return a is b
    if isinstance(a, (int, Decimal)) and isinstance(b, (int, Decimal)):
        return Decimal(a) == Decimal(b)
    if isinstance(a, str) and isinstance(b, str):
        return a == b
    if isinstance(a, Obj) != isinstance(b, Obj):
        return False
    if isinstance(a, Obj):
        return len(a) == len(b) and all(ka == kb and same(x, y) for (ka, x), (kb, y) in zip(a, b))
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return False


def expected(b):
    """What Python makes of `b`: ("badutf8",), ("err",), ("skip",) for a known
    difference, or ("ok", value)."""
    try:
        text = b.decode("utf-8")
    except UnicodeDecodeError:
        return ("badutf8",)
    try:
        v = py_parse(text)
    except (ValueError, Refused):
        return ("err",)
    except RecursionError:
        return ("err",) if text.count("[") + text.count("{") > MAX_DEPTH else ("skip",)
    if has_lone_surrogate(v):
        return ("skip",)
    if depth_of(v) > MAX_DEPTH:
        return ("err",)
    return ("ok", v)


def check(b, line):
    """What is wrong with punk's answer `line` for the JSON text `b`, or None."""
    want = expected(b)
    fields = line.split("\t")
    got = fields[0]
    if want[0] == "skip":
        return None
    if got == "roundtrip":
        return "the encoding of the parsed value doesn't parse back to it: " + fields[1]
    if want[0] != got:
        return "Python says %s, punk says %s" % (want[0], line)
    if got != "ok":
        return None
    _, int_text, float_ok, dec_ok, encoded = fields
    v = want[1]
    try:
        again = py_parse(encoded)
    except (ValueError, Refused):
        return "punk encodes it as invalid JSON: " + encoded
    if not same(v, again):
        return "punk parses it as " + encoded
    is_number = isinstance(v, (int, Decimal)) and not isinstance(v, bool)
    if isinstance(v, int) and not isinstance(v, bool) and -(2**63) <= v < 2**63:
        if int_text != str(v):
            return "D.int gives %s, not %d" % (int_text, v)
    elif int_text != "-":
        # A whole number written with an exponent (`1e2`) may be an Int, as
        # Roc's I64.fromStr reads it; anything else may not.
        whole = isinstance(v, Decimal) and v.is_finite() and v == v.to_integral_value() and -(2**63) <= v < 2**63
        if not whole or Decimal(int_text) != v:
            return "D.int gives %s for %s" % (int_text, encoded)
    if not is_number and (float_ok == "ok" or dec_ok == "ok"):
        return "D.float or D.dec decodes what is not a number"
    return None


def run_batch(program, batch):
    # `x` first, so an empty text is a line too.
    data = "".join("x" + b.hex() + "\n" for b in batch)
    p = subprocess.run([program], input=data.encode(), capture_output=True, cwd=ROOT)
    # Split on line breaks only: the encoded values can hold U+2028.
    lines = p.stdout.decode("utf-8", "replace").split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if p.returncode != 0 or len(lines) != len(batch):
        return None, p.stderr.decode("utf-8", "replace")[-2000:]
    return lines, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cases", type=int, default=3000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--batch", type=int, default=500)
    ap.add_argument("--punk", default=os.path.join(ROOT, "zig-out", "bin", "punk"))
    args = ap.parse_args()

    program = os.path.join(ROOT, ".zig-cache", "fuzz-json")
    build = subprocess.run([args.punk, "build", "--output=" + program, PROGRAM], capture_output=True, text=True, cwd=ROOT)
    if build.returncode != 0:
        print(build.stdout + build.stderr)
        sys.exit(1)

    all_cases = cases(args.seed, args.cases)
    failures = []
    counts = {}
    for start in range(0, len(all_cases), args.batch):
        batch = all_cases[start:start + args.batch]
        lines, err = run_batch(program, batch)
        if lines is None:
            # A crash: find the cases that cause it, one by one.
            for b in batch:
                one, err1 = run_batch(program, [b])
                if one is None:
                    failures.append((b, "the program crashes: " + err1.strip().splitlines()[-1] if err1.strip() else "the program crashes"))
                else:
                    lines_b = one[0]
                    counts[lines_b.split("\t")[0]] = counts.get(lines_b.split("\t")[0], 0) + 1
                    problem = check(b, lines_b)
                    if problem:
                        failures.append((b, problem))
            continue
        for b, line in zip(batch, lines):
            counts[line.split("\t")[0]] = counts.get(line.split("\t")[0], 0) + 1
            problem = check(b, line)
            if problem:
                failures.append((b, problem))
    for b, problem in failures[:30]:
        print("FAIL %r (hex %s): %s" % (b[:200], b[:200].hex(), problem))
    summary = ", ".join("%d %s" % (n, k) for k, n in sorted(counts.items()))
    print("json fuzz: %d cases (seed %d): %s; %d failures" % (len(all_cases), args.seed, summary, len(failures)))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
