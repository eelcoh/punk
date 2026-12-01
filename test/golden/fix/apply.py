#!/usr/bin/env python3
"""Applies the fixes of `punk check --json` to a .punk file the way an agent
would: check, apply the fix of the first problem that has one, check
again, until no problem has a fix. Prints the file as it ends up.

    python3 -I test/golden/fix/apply.py PUNK FILE.punk
"""

import json
import subprocess
import sys


def apply(text, edits):
    lines = text.split("\n")
    starts = [0]
    for line in lines:
        starts.append(starts[-1] + len(line.encode()) + 1)
    data = text.encode()
    for e in reversed(edits):
        start = starts[e["line"] - 1] + e["column"] - 1
        end = starts[e["endLine"] - 1] + e["endColumn"] - 1
        old = e["oldText"].encode()
        if data[start:end] != old:
            sys.exit("the edit's oldText %r is not at %d:%d" % (e["oldText"], e["line"], e["column"]))
        data = data[:start] + e["newText"].encode() + data[end:]
    return data.decode()


def main():
    punk, path = sys.argv[1], sys.argv[2]
    for _ in range(10):
        out = subprocess.run([punk, "check", "--json", path], capture_output=True, text=True).stdout
        problems = json.loads(out)["problems"]
        fix = next((p["fix"] for p in problems if p["fix"]), None)
        if fix is None:
            break
        with open(path) as f:
            text = f.read()
        with open(path, "w") as f:
            f.write(apply(text, fix["edits"]))
    with open(path) as f:
        sys.stdout.write(f.read())


main()
