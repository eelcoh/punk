#!/usr/bin/env python3
"""`punk repl` over stdin (ADR 0033, #142).

Feeds `punk repl` a session on stdin, as a pipe, and checks what it
prints: values and types in punk syntax, definitions kept between entries,
a redefinition that re-checks a later definition, multi-line entries, a
type the table can't map, punk check's error text placed in the entry, a
refused effect, and the five-second limit that keeps the session.

    python3 -I test/repl.py [zig-out]
"""

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out")
punk = out / "bin" / "punk"
failures = []


def session(text, timeout=120, cwd=None, env=None):
    run = subprocess.run(
        [str(punk.resolve()), "repl"],
        input=text,
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return run.stdout, run.stderr, run.returncode


def expect_lines(name, text, want, cwd=None, env=None):
    got, err, code = session(text, cwd=cwd, env=env)
    lines = [line for line in got.splitlines() if line.strip()]
    missing = [w for w in want if w not in lines]
    if missing or code != 0:
        failures.append(f"{name}: missing {missing!r}, exit {code}\n--- stdout\n{got}--- stderr\n{err}")
    return got


def expect_text(name, text, want, cwd=None):
    got, err, code = session(text, cwd=cwd)
    missing = [w for w in want if w not in got]
    if missing or code != 0:
        failures.append(f"{name}: missing {missing!r}, exit {code}\n--- stdout\n{got}--- stderr\n{err}")
    return got


expect_lines("values and types", """\
List.map (fn x -> x * 2) [ 1, 2, 3 ]
String.fromInt 42
Just 3
( 1, "x" )
""", [
    "[ 2.0, 4.0, 6.0 ] : List Dec",
    '"42" : Str',
    "Just 3.0 : Maybe Dec",
    '( 1.0, "x" ) : ( Dec, Str )',
])

expect_lines("definitions are kept", """\
double : Int -> Int
double n =
    n * 2

double 21
person = { name = "Ada", born = 1815 }
person.name
""", [
    "double : Int -> Int",
    "42 : Int",
    "person : { born : Dec, name : Str }",
    '"Ada" : Str',
])

expect_lines("a redefinition re-checks what follows", """\
f x = x + 1
g = f 1
f x = x + 10
g
""", [
    "11.0 : Dec",
])

expect_lines("a redefinition drops what no longer checks", """\
f : Int -> Int
f x =
    x + 1

g = f 1 + 1
f : Str -> Str
f s =
    s

f "a"
""", [
    "f : Str -> Str",
    "g no longer checks with the new definition, so it was dropped. Enter it again to see why.",
    '"a" : Str',
])

expect_lines("a multi-line case and a type", """\
type Shape = Circle Float | Square Float

area shape =
    case shape of
        Circle r ->
            3 * r * r

        Square s ->
            s * s

area (Square 3)
Circle 2
""", [
    "type Shape",
    "9.0 : Dec",
    "Circle 2.0 : Shape",
])

expect_text("a type error is punk check's, placed in the entry", """\
double : Int -> Int
double n = n * 2

double "a"
""", [
    "-- Type Mismatch -- repl:1:8",
    "This string literal is being used where a non-string type is needed.",
])

expect_text("an effect is refused", """\
Stdout.line! "hi"
""", [
    "`Stdout.line!` has effects, and the REPL runs pure code only.",
])

expect_lines(":type does not need a value", """\
:type List.map
:t 1 + 2
""", [
    "(a -> b) -> List a -> List b",
    "number",
])

expect_lines("a numeric function stays polymorphic", """\
f x = x + 1
three : Int
three = 3

f three
f 1.5
""", [
    "f : number -> number",
    "4 : Int",
    "2.5 : Dec",
])

# PUNK_REPL_ANSWER_LIMIT lowers the 16 MiB limit to 64 KiB, so a slow runner
# reaches it well within the five seconds.
expect_lines("a value too large to show keeps the session", """\
keep = 7
String.repeat 100000 "a"
keep
""", [
    "The value is too large to show (more than 64 KiB). The session is kept.",
    "7.0 : Dec",
], env={**os.environ, "PUNK_REPL_ANSWER_LIMIT": str(64 * 1024)})

got = expect_text("the five-second limit keeps the session", """\
keep = 7
loop n = loop (n + 1)

loop 0
keep
""", [
    "Stopped after 5 seconds. The session is kept.",
])
if "7.0 : Dec" not in got:
    failures.append(f"the five-second limit keeps the session: keep is gone\n{got}")

# In a project: its modules can be imported, and :reload reads an edit.
with tempfile.TemporaryDirectory() as tmp:
    project = pathlib.Path(tmp) / "imports"
    shutil.copytree("examples/imports", project, ignore=shutil.ignore_patterns(".punk", "build"))
    math = project / "src" / "Math.punk"
    edited = math.read_text().replace("double x =\n    x * 2", "double x =\n    x * 3")
    if edited == math.read_text():
        failures.append("project imports: could not find `double` in examples/imports/src/Math.punk")
    proc = subprocess.Popen([str(punk.resolve()), "repl"], cwd=project, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    proc.stdin.write("import Math\n\nMath.double 21\n\nanswer = Math.double 2\n\n")
    proc.stdin.flush()
    first = []
    while "answer : Int" not in first:
        line = proc.stdout.readline()
        if not line:
            break
        first.append(line.strip())
    math.write_text(edited)
    proc.stdin.write(":reload\nMath.double 21\n\nanswer\n\n")
    got, err = proc.communicate(timeout=120)
    lines = first + [line for line in got.splitlines() if line.strip()]
    for want in ["42 : Int", "answer : Int", "63 : Int", "6 : Int"]:
        if want not in lines:
            failures.append(f"project imports: missing {want!r}\n--- stdout\n" + "\n".join(lines) + f"\n--- stderr\n{err}")
    got = expect_text("a project's error is placed in the entry", """\
import Math

Math.double "a"
""", ["-- Type Mismatch -- repl:1:13"], cwd=project)

# A project larger than the engine's 1 MiB request line, and a module that
# imports the platform, which the REPL leaves out.
with tempfile.TemporaryDirectory() as tmp:
    project = pathlib.Path(tmp) / "imports"
    shutil.copytree("examples/imports", project, ignore=shutil.ignore_patterns(".punk", "build"))
    for n in range(3):
        (project / "src" / f"Big{n}.punk").write_text(
            f"module Big{n} exposing (text)\n\n\ntext : Str\ntext =\n    \"" + "a" * 400_000 + "\"\n")
    (project / "src" / "Fx.punk").write_text(
        "module Fx exposing (greet!)\n\nimport Platform.Stdout as Stdout\n\n\ngreet! : Str => {}\ngreet! name =\n    Stdout.line! name\n")
    (project / "src" / "Hello.punk").write_text(
        "module Hello exposing (hello!)\n\nimport Fx\n\n\nhello! : {} => {}\nhello! _ =\n    Fx.greet! \"hello\"\n")
    modules = len(list((project / "src").glob("*.punk"))) - 3  # not Main, Fx or Hello
    expect_lines("a large project", """\
import Big1

String.length Big1.text

import Math

Math.double 21
""", [
        f"Loaded {modules} modules.",
        "Fx.punk imports the platform, so it can't be imported here: the REPL runs pure code only.",
        "Hello.punk imports Fx, which reaches the platform, so it can't be imported here: the REPL runs pure code only.",
        "400000 : Int",
        "42 : Int",
    ], cwd=project)

if failures:
    print("repl.py: `punk repl` printed the wrong thing:", file=sys.stderr)
    for failure in failures:
        print("  " + failure.replace("\n", "\n  "), file=sys.stderr)
    sys.exit(1)
print("repl.py: ok")
