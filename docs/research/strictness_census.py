#!/usr/bin/env python3
"""Reproduce #44's lexical census; this does not implement ADR 0036."""
import collections
import hashlib
import json
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
HERE = pathlib.Path(__file__).resolve().parent
SNAPSHOT = HERE / "strictness-census.json"


def run(files):
    command = ["zig", "run", "--dep", "frontend",
               "-Mroot=docs/research/strictness_census.zig",
               "-Mfrontend=src/punk/translate.zig", "--", *files]
    result = subprocess.run(command, cwd=ROOT, check=True, capture_output=True, text=True)
    return [json.loads(line) for line in result.stdout.splitlines()]


def sha(path):
    return hashlib.sha256((ROOT / path).read_bytes()).hexdigest()


def census():
    tracked = subprocess.check_output(["git", "ls-files", "-z", "--", "*.punk"], cwd=ROOT)
    files = sorted(path.decode() for path in tracked.split(b"\0") if path)
    groups = {"examples": [], "workspace-domain": [], "packages": []}
    for path in files:
        if path.startswith("examples/"):
            groups["examples"].append(path)
        elif path.startswith("tools/new/workspace/"):
            groups["workspace-domain"].append(path)
        elif path.startswith("packages/"):
            groups["packages"].append(path)
    selected = sorted(path for paths in groups.values() for path in paths)
    rows = run(selected)  # A lexer failure stops the census; never publish partial success.
    existing = json.loads(SNAPSHOT.read_text()) if SNAPSHOT.exists() else {}
    result = {
        "schema": 1,
        "kind": "lexical-candidates-not-strict-mode-measurements",
        "baseline_commit": existing.get("baseline_commit") or subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        "zig_version": subprocess.check_output(["zig", "version"], text=True).strip(),
        "lexer_sha256": sha("src/punk/translate.zig"),
        "sources": {path: sha(path) for path in selected},
        "groups": {},
        "rows": rows,
    }
    for group, paths in groups.items():
        subset = [row for row in rows if row["file"] in paths]
        result["groups"][group] = {
            "files": len(paths),
            "counts": dict(sorted(collections.Counter(row["kind"] for row in subset).items())),
        }
    rows = result.pop("rows")
    metadata = json.dumps(result, indent=2, sort_keys=True).rstrip()[:-1].rstrip()
    ledger = ",\n".join("    " + json.dumps(row, sort_keys=True, separators=(",", ":")) for row in rows)
    return metadata + ',\n  "rows": [\n' + ledger + '\n  ]\n}\n' 


def selftest():
    with tempfile.TemporaryDirectory(prefix="codex-2-44-lexer-") as temporary:
        path = pathlib.Path(temporary) / "Sample.punk"
        path.write_text('''module Sample exposing (..)
-- x + y and Int.checkedAdd inside a comment are not code.
s = "x * y Result"
c = '+'
f x =
    x + 1
    |> Int.checkedAdd 2
n = -1
''')
        rows = run([str(path)])
        assert [row["spelling"] for row in rows if row["kind"] == "arithmetic-token"] == ["+", "-"]
        assert [row["spelling"] for row in rows if row["kind"] == "checked-name-spelling"] == ["Int.checkedAdd"]
        assert not any(row["kind"] == "result-syntax" for row in rows)
        assert next(row for row in rows if row["spelling"] == "+")["owner_hint"] == "f"
    print("strictness census lexer controls passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        selftest()
    elif sys.argv[1:] in ([], ["--check"]):
        text = census()
        if sys.argv[1:] == ["--check"]:
            if not SNAPSHOT.exists() or SNAPSHOT.read_text() != text:
                raise SystemExit("census differs; inspect source/version changes before regenerating")
            print("strictness census matches source hashes and rows")
        else:
            SNAPSHOT.write_text(text)
            print("wrote", SNAPSHOT.relative_to(ROOT))
    else:
        raise SystemExit("usage: strictness_census.py [--check | --selftest]")
