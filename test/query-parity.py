#!/usr/bin/env python3
"""Check golden SQL and render each compiled Postgres query in the corpus."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check_renderer_fixture(renderer):
    fixtures = Path("platforms/server/postgres/tests/fixtures")
    expected = (fixtures / "query-ir-direct.tsv").read_bytes()
    manifest = {
        "postgres_schema": json.loads((fixtures / "query-ir-direct-schema.json").read_bytes()),
        "postgres_query_ir": [line.split(b"\t", 1)[0].decode() for line in expected.splitlines()],
    }
    manifest["postgres_keys"] = {
        table: [name for name, _ in sorted(
            ((name, column["key_order"]) for name, column in columns.items()
             if "key_order" in column), key=lambda entry: entry[1])]
        for table, columns in manifest["postgres_schema"].items()
        if any("key_order" in column for column in columns.values())
    }
    actual = subprocess.run(
        [renderer], input=json.dumps(manifest).encode(), capture_output=True, check=True
    )
    if actual.stdout != expected:
        raise SystemExit(f"unexpected rendered query output: {actual.stdout!r}")
    manifest["postgres_query_ir"].append('{"version":2}')
    invalid = subprocess.run([renderer], input=json.dumps(manifest).encode(), capture_output=True)
    if invalid.returncode == 0 or invalid.stdout or b"unsupported query IR version 2" not in invalid.stderr:
        raise SystemExit(f"expected version error without output: {invalid}")
    composite = Path("examples/memberships/.punk/capabilities.json").read_bytes()
    actual = subprocess.run([renderer], input=composite, capture_output=True, check=True)
    expected = (fixtures / "query-ir-composite.tsv").read_bytes()
    if actual.stdout != expected:
        raise SystemExit("composite-key query IR differs from its golden SQL")


def render_app(renderer, collector, entry, cwd=None):
    record = json.loads(subprocess.check_output([collector, entry], cwd=cwd))
    expected = {}
    for query in record["queries"]:
        encoded = query["encoded"]
        if not encoded:
            location = f'{query["file"]}:{query["line"]}'
            raise SystemExit(f"{location}: compiled query has no IR")
        expected.setdefault(encoded.encode(), None)

    rendered = subprocess.run(
        [renderer], input=record["manifest"].encode(), capture_output=True
    )
    if rendered.returncode:
        raise SystemExit(f"{entry}: {rendered.stderr.decode(errors='replace')}")
    pairs = [line.partition(b"\t") for line in rendered.stdout.splitlines()]
    if any(not separator or not sql for _, separator, sql in pairs):
        raise SystemExit(f"{entry}: expected an IR and its SQL on each renderer output line")
    if [ir for ir, _, _ in pairs] != list(expected):
        raise SystemExit(f"{entry}: renderer output differs from the compiled query IR list")
    return len(record["queries"])


def render_corpus(renderer, collector, label, entries, cwd=None):
    print(f"Query IR rendering: {label}")
    covered = sum(render_app(renderer, collector, entry, cwd) for entry in entries)
    print(f"  Apps scanned {len(entries)}. Rendered query sites {covered}.")
    return covered


def test_benchmark(punk, app, platforms):
    cargo = app / ".punk/host/Cargo.toml"
    cargo.write_text(
        cargo.read_text().replace(
            'path = "../../../../../platforms/', f'path = "{platforms}/'
        )
    )
    subprocess.run([punk, "test"], cwd=app, check=True)


def check_review(punk, renderer):
    app = Path("examples/shortener-postgres/src/Main.punk")
    manifest = Path("examples/shortener-postgres/.punk/capabilities.json").read_bytes()
    expected = subprocess.check_output([renderer], input=manifest)
    env = dict(os.environ)
    env.pop("PUNK_QUERY_RENDERER", None)
    actual = subprocess.check_output([punk, "review", "--queries", app], env=env)
    if not expected or actual != expected:
        raise SystemExit("punk review --queries differs from the Postgres renderer")


def check_build_manifest(punk):
    baseline = Path("examples/todos")
    with tempfile.TemporaryDirectory(prefix="punk-query-manifest-") as directory:
        app = Path(directory)
        shutil.copytree(baseline / "src", app / "src")
        shutil.copy(baseline / "punk.toml", app)
        (app / ".punk").mkdir()
        shutil.copy(baseline / ".punk/capabilities.json", app / ".punk")
        manifest_path = app / ".punk/capabilities.json"
        manifest = json.loads(manifest_path.read_text())
        # Retain Main's insert IR and leave the queries in Store unlisted.
        manifest["postgres_query_ir"] = [
            ir for ir in manifest["postgres_query_ir"] if json.loads(ir)["operation"] == "insert"
        ]
        manifest_path.write_text(json.dumps(manifest))
        for command in ("build", "test"):
            result = subprocess.run(
                [punk, command, "src/Main.punk"], cwd=app, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
            if result.returncode == 0 or "P504:" not in result.stdout or "Store.punk" not in result.stdout:
                raise SystemExit(f"punk {command} did not report the missing query IR in Store:\n{result.stdout}")
        subprocess.run([punk, "check", "--schema", "src/Main.punk"], cwd=app, check=True)
        # Run the pure Db.toSql expectation with the regenerated IR.
        subprocess.run([punk, "test", "src/Main.punk"], cwd=app, check=True)


def app_of(project):
    for line in (project / "punk.toml").read_text().splitlines():
        key, _, value = line.partition("=")
        if key.strip() == "main":
            return project / value.strip().strip('"')
    # An [app] without one has src/Main.punk (ADR 0029).
    return project / "src/Main.punk"


def main(renderer, collector, punk=None):
    renderer = Path(renderer).resolve()
    collector = Path(collector).resolve()
    punk = Path(punk).resolve() if punk else None
    check_renderer_fixture(renderer)
    render_corpus(renderer, collector, "composite-key app", ["examples/memberships/src/Main.punk"])
    if punk:
        # A query-free CLI app must work even without the Postgres helper.
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, PUNK_QUERY_RENDERER=str(Path(directory) / "missing"))
            subprocess.run([punk, "check", "examples/elm.punk"], env=env, check=True)
            # Exercise the same override on a real query to catch silent fallback.
            result = subprocess.run(
                [punk, "test", "examples/todos/src/Main.punk"], env=env, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
            if result.returncode == 0 or "P506:" not in result.stdout:
                raise SystemExit(f"expected a missing renderer diagnostic:\n{result.stdout}")
        check_review(punk, renderer)
        check_build_manifest(punk)

    golden = {Path("test/golden/fmt/server/Server.punk")}
    for line in Path("test/golden/cases.txt").read_text().splitlines():
        fields = line.split()
        if fields and not fields[0].startswith("#"):
            golden.add(Path("examples") / fields[1])
    render_corpus(renderer, collector, "golden apps", sorted(golden))

    manifests = subprocess.check_output(
        ["git", "ls-files", "-z", "--", "examples/**/capabilities.json"]
    ).decode().split("\0")
    # .punk/capabilities.json of a project: its app is the main of its punk.toml.
    examples = sorted({app_of(Path(path).parent.parent) for path in manifests if path} - golden)
    if not render_corpus(renderer, collector, "other example apps", examples):
        raise SystemExit("no example queries were rendered")

    patches = sorted(Path("bench/agent/reference/punk").glob("*.patch"))
    if not patches:
        raise SystemExit("no Punk benchmark references found")
    baseline = Path("examples/tutorial/notes-users")
    with tempfile.TemporaryDirectory(prefix="punk-query-parity-") as directory:
        for patch in patches:
            app = Path(directory) / patch.stem
            shutil.copytree(
                baseline, app, ignore=shutil.ignore_patterns("target", "zig-out", ".zig-cache")
            )
            subprocess.run(["git", "apply", str(patch.resolve())], cwd=app, check=True)
            render_corpus(
                renderer, collector, f"benchmark {patch.stem}", ["src/Main.punk"], cwd=app
            )
            if punk:
                test_benchmark(punk, app, Path("platforms").resolve())


if __name__ == "__main__":
    main(*sys.argv[1:])
