#!/usr/bin/env python3
"""Shadow run of punk's own type checker (src/punk/infer.zig, spike #355).

Runs `punk-project infer` on every .punk file of the repository and
compares its verdict with Roc's: every program here builds, so the checker
must find nothing, except in the files listed in test/infer/known.txt.
Every program in test/infer/fail/ has a type error, which it must find.
Prints the share of names whose type it knew.

    python3 test/infer-shadow.py [zig-out]

With INFER_SHADOW_RECORD=path it also writes the run's summary there as
JSON, whether it passes or not: CI uploads it on every run of `main`, and
the weekly job .github/workflows/infer-shadow-record.yml appends the week's
result to an issue (the record of ADR 0021's amendment, #432).
"""

import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "zig-out")
    project = os.path.join(out, "libexec", "punk-project")
    compiler = os.path.join(out, "libexec", "punk")
    files = subprocess.run(["git", "ls-files", "*.punk"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()
    files = [f for f in files if not f.startswith(("test/golden/", "test/fuzz/", "src/punk/fuzz"))]
    known = {}
    with open(os.path.join(ROOT, "test", "infer", "known.txt")) as f:
        for line in f:
            if line.strip() and not line.startswith("#"):
                path, reason = line.split(None, 1)
                known[path] = reason.strip()
    result = subprocess.run([project, compiler, "infer", *files], cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"punk-project infer failed:\n{result.stderr}")
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    # The verdicts must not depend on the order of the files (#432).
    backwards = subprocess.run([project, compiler, "infer", *reversed(files)], cwd=ROOT, capture_output=True, text=True)
    if backwards.returncode != 0:
        sys.exit(f"punk-project infer failed on the files in reverse order:\n{backwards.stderr}")
    if sorted(backwards.stdout.splitlines()) != sorted(result.stdout.splitlines()):
        sys.exit("infer shadow: the verdicts change when the files are read in reverse order")
    failures = []
    known_names = unknown_names = 0
    for r in rows:
        f = r["file"]
        if "error" in r:
            failures.append(f"{f}: {r['error']}")
            continue
        problems = r["problems"]
        if f.startswith("test/infer/fail/"):
            if not problems:
                failures.append(f"{f}: has a type error, but the checker found none")
            continue
        known_names += r["known"]
        unknown_names += r["unknown"]
        if problems and f not in known:
            p = problems[0]
            failures.append(f"{f}:{p['line']}:{p['column']}: {p['message']}")
        if not problems and f in known:
            failures.append(f"{f}: listed in test/infer/known.txt, but the checker found nothing: remove the line")
    total = known_names + unknown_names
    share = 100 * known_names / total if total else 0
    print(f"infer shadow: {len(rows)} files, {share:.1f}% of names typed ({known_names} of {total}), {len(known)} known differences")
    record = os.environ.get("INFER_SHADOW_RECORD")
    if record:
        commit = os.environ.get("GITHUB_SHA") or subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        with open(record, "w") as f:
            json.dump({
                "commit": commit,
                "files": len(rows),
                "names": total,
                "typed": known_names,
                "known": sorted(known),
                "must_fail": sum(1 for r in rows if r["file"].startswith("test/infer/fail/")),
                "failures": failures,
            }, f, indent=2)
            f.write("\n")
    if failures:
        print("\n".join(failures))
        sys.exit(1)


if __name__ == "__main__":
    main()
