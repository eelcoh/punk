#!/usr/bin/env python3
"""Shadow run of punk's own type checker (src/punk/infer.zig, spike #355).

Runs `punk-project infer` on every .punk file of the repository and
compares its verdict with Roc's: every program here builds, so the checker
must find nothing, except in the files listed in test/infer/known.txt.
Every program in test/infer/fail/ has a type error, which it must find.
Prints the share of names whose type it knew.

It also runs the checker on the variants of test/conformance.py (every
import given a new alias; the main module split in two), which must not
change what a program means: a project's variant must get a type error
exactly when the project itself does (#456).

    python3 test/infer-shadow.py [zig-out]

With INFER_SHADOW_RECORD=path it also writes the run's summary there as
JSON, whether it passes or not: CI uploads it on every run of `main`, and
the weekly job .github/workflows/infer-shadow-record.yml appends the week's
result to an issue (the record of ADR 0021's amendment, #432).
"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def conformance():
    """test/conformance.py as a module: its projects and variants."""
    spec = importlib.util.spec_from_file_location("conformance", os.path.join(ROOT, "test", "conformance.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def project_files(directory):
    """The .punk files of a project, without its generated `.punk` folder."""
    return sorted(
        str(f) for f in Path(directory).glob("**/*.punk")
        if f.is_file() and ".punk" not in f.relative_to(directory).parts[:-1]
        and not any(p in ("target", "zig-out", ".zig-cache") for p in f.parts)
    )


def variants(project, compiler, rows):
    """The checker on each conformance variant of each project: a list of
    {project, variant, files, typed, names, agrees} and the failures. The
    original agrees with Roc when it has no problem, or is listed as known;
    a variant must have a problem exactly when its original has one."""
    conf = conformance()
    os.chdir(ROOT)  # conformance.projects() looks from the repository root
    by_file = {r["file"]: r for r in rows}
    out, failures = [], []
    for directory in conf.projects():
        if not conf.main_file(directory):
            continue
        originals = [by_file[f] for f in project_files(directory) if f in by_file]
        if not originals:
            continue
        original_problems = any(r.get("problems") for r in originals)
        for name, change in conf.VARIANTS:
            copy_dir = directory.parent / f".conformance-{directory.name}-{name}"
            try:
                copy = conf.variant(directory, name, change)
            except conf.Unsplittable:
                shutil.rmtree(copy_dir, ignore_errors=True)
                continue
            try:
                result = subprocess.run([project, compiler, "infer", *project_files(copy)], cwd=ROOT, capture_output=True, text=True)
            finally:
                shutil.rmtree(copy, ignore_errors=True)
            if result.returncode != 0:
                failures.append(f"{name} {directory}: punk-project infer failed: {result.stderr.strip()[:500]}")
                continue
            got = [json.loads(line) for line in result.stdout.splitlines()]
            errors = [r for r in got if "error" in r]
            problems = [r for r in got if r.get("problems")]
            agrees = not errors and bool(problems) == original_problems
            if errors:
                failures.append(f"{name} {directory}: {errors[0]['file']}: {errors[0]['error']}")
            elif not agrees:
                if problems:
                    p = problems[0]["problems"][0]
                    failures.append(f"{name} {directory}: {problems[0]['file']}:{p['line']}:{p['column']}: {p['message']} (the original has no type error)")
                else:
                    failures.append(f"{name} {directory}: no type error, but the original has one")
            out.append({
                "project": str(directory),
                "variant": name,
                "files": len(got),
                "typed": sum(r.get("known", 0) for r in got),
                "names": sum(r.get("known", 0) + r.get("unknown", 0) for r in got),
                "agrees": agrees,
            })
    return out, failures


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
    split, split_failures = variants(project, compiler, rows)
    failures += split_failures
    print(f"infer shadow: {len(split)} conformance variants, {sum(1 for v in split if v['agrees'])} agree with their original")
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
                "variants": len(split),
                "variants_agreed": sum(1 for v in split if v["agrees"]),
                "failures": failures,
            }, f, indent=2)
            f.write("\n")
    if failures:
        print("\n".join(failures))
        sys.exit(1)


if __name__ == "__main__":
    main()
