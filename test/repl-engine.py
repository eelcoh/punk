#!/usr/bin/env python3
"""`libexec/punk repl --json`, the engine of `punk repl` (ADR 0033, #142).

Talks to the engine the way `punk repl` does: one JSON request per line,
one JSON answer per line. It checks a value, a definition used later, a
redefinition, a type request, a compile error, a parse error, a crash and a
reset. ci.sh runs it, so the upstream job runs it with a new Roc before it
pins that: a Roc change to its REPL session that breaks the engine fails
here.

    python3 -I test/repl-engine.py [zig-out]
"""

import json
import pathlib
import subprocess
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out")
engine = out / "libexec" / "punk"

proc = subprocess.Popen(
    [str(engine), "repl", "--json"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
failures = []


def ask(request):
    proc.stdin.write(json.dumps(request) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    if not line:
        sys.exit(f"repl-engine.py: the engine stopped after {request!r}:\n{proc.stderr.read()}")
    return json.loads(line)


def only(answer):
    results = answer.get("results")
    if not isinstance(results, list) or len(results) != 1:
        failures.append(f"expected one result, got {answer!r}")
        return {}
    return results[0]


def expect(what, got, **want):
    for key, value in want.items():
        if got.get(key) != value:
            failures.append(f"{what}: {key} = {got.get(key)!r}, expected {value!r} (in {got!r})")


# A number literal's type stays open in Roc (`a where [a.plus ...]`); the
# session gives a defined name its default, Dec.
expect("a value", only(ask({"entry": "1 + 2"})), kind="value", value="3.0")
expect("a string", only(ask({"entry": 'Str.concat("a", "b")'})), kind="value", value='"ab"', type="Str")
expect("a list", only(ask({"entry": "[1, 2, 3].map(|n| n * 2)"})), kind="value", value="[2.0, 4.0, 6.0]")
expect("a definition", only(ask({"entry": 'name = "punk"'})), kind="definition", name="name", definition="value", type="Str")
expect("a definition used", only(ask({"entry": "Str.concat(name, \"!\")"})), kind="value", value='"punk!"', type="Str")
expect("a redefinition", only(ask({"entry": "name = 42"})), kind="definition", name="name")
expect("the redefinition used", only(ask({"entry": "name + 1"})), kind="value", value="43.0")
expect("a type request", ask({"type": "name"}), type="Dec")
expect("a function", only(ask({"entry": "double = |n| n * 2"})), kind="definition", name="double")
expect("two statements", ask({"entry": "x = 5\ndouble(x)"}), results=[
    {"kind": "definition", "name": "x", "definition": "value", "type": "Dec"},
    {"kind": "value", "value": "10.0", "type": "Dec"},
])

error = only(ask({"entry": 'name + "a"'}))
expect("a type error", error, kind="diagnostic", diagnostic="compile")
if "type mismatch" not in error.get("message", "") or "\x1b[" in error.get("message", ""):
    failures.append(f"a type error: expected a plain-text TYPE MISMATCH report, got {error!r}")
type_error = ask({"type": 'name + "a"'})
expect("a type request that doesn't check", type_error, diagnostic="compile")
if "type mismatch" not in type_error.get("message", ""):
    failures.append(f"a type request that doesn't check: expected its report, got {type_error!r}")
expect("a parse error", only(ask({"entry": "1 +"})), kind="diagnostic")
# The REPL evaluates while it compiles, so a crash is a compile-time report.
crash = only(ask({"entry": '{ crash "boom" }'}))
expect("a crash", crash, kind="diagnostic", diagnostic="compile")
if "boom" not in crash.get("message", ""):
    failures.append(f"a crash: expected its message in the report, got {crash!r}")
expect("a bad request", ask({"what": 1}), error='The request is not a JSON object with "entry", "type", "reset", "module" or "modules".')
expect("modules", ask({"modules": [{"name": "Twice", "source": "Twice := [].{\n    of = |n| n * 2\n}\n"}]}), ok=True)
expect("an import of a module", only(ask({"entry": "import Twice"})), kind="definition", definition="import")
expect("a module's function", only(ask({"entry": "Twice.of(21)"})), kind="value", value="42.0")
expect("a reset", ask({"reset": True}), ok=True)
expect("after the reset", only(ask({"entry": "name"})), kind="diagnostic", diagnostic="compile")

# A project larger than one request line: a module a line, then `modules`.
big = "Big := [].{\n    text = \"" + "a" * 400_000 + "\"\n}\n"
for n in range(3):
    expect(f"module {n}", ask({"module": {"name": f"Big{n}", "source": big.replace("Big :=", f"Big{n} :=")}}), ok=True)
expect("modules after module", ask({"modules": [{"name": "Twice", "source": "Twice := [].{\n    of = |n| n * 2\n}\n"}]}), ok=True)
expect("an import of a kept module", only(ask({"entry": "import Big2"})), kind="definition", definition="import")
expect("a module given with them", only(ask({"entry": "import Twice"})), kind="definition", definition="import")
expect("a value after the large modules", only(ask({"entry": "Twice.of(2)"})), kind="value", value="4.0")

proc.stdin.close()
if proc.wait(timeout=30) != 0:
    failures.append(f"the engine exited with {proc.returncode} at the end of its input:\n{proc.stderr.read()}")


if failures:
    print("repl-engine.py: `libexec/punk repl --json` answered wrongly:", file=sys.stderr)
    for failure in failures:
        print("  " + failure, file=sys.stderr)
    sys.exit(1)
print("repl-engine.py: ok")
