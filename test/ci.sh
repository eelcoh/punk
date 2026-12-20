#!/bin/sh
# Everything CI runs (.github/workflows/punk.yml). Runs locally too, from the
# repo root; the Postgres and Mongo tests need PUNK_TEST_POSTGRES and
# PUNK_TEST_MONGO.
#
# Usage:
#   sh test/ci.sh                              # run all stages
#   sh test/ci.sh build|compiler|hosts|examples|new ...
#
# Environment:
#   ZIG_BUILD_FLAGS   extra flags for `zig build`, e.g. `--fork=../roc`
#   CARGO_TARGET_DIR  shared Rust target directory (defaults to target/ci)
#   PUNK_SKIP_BUILD   set to 1 when zig-out/bin/punk is already built (CI)
set -eu

root=$(pwd)
if [ -z "${CARGO_TARGET_DIR:-}" ]; then
    CARGO_TARGET_DIR="$root/target/ci"
else
    case "$CARGO_TARGET_DIR" in
        /*) ;;
        *) CARGO_TARGET_DIR="$root/$CARGO_TARGET_DIR" ;;
    esac
fi
export CARGO_TARGET_DIR

compiler_built=0
cli_host_built=0

run_build() {
    # shellcheck disable=SC2086
    zig build ${ZIG_BUILD_FLAGS:-}
    compiler_built=1
}

ensure_compiler() {
    if [ "${PUNK_SKIP_BUILD:-0}" = "1" ]; then
        if [ ! -x zig-out/bin/punk ]; then
            echo "ci.sh: PUNK_SKIP_BUILD=1 but zig-out/bin/punk is missing" >&2
            exit 1
        fi
        return
    fi
    if [ "$compiler_built" -eq 0 ]; then
        run_build
    fi
}

ensure_cli_host() {
    if [ "$cli_host_built" -eq 0 ]; then
        sh test/setup.sh
        cli_host_built=1
    fi
}

run_compiler() {
    zig test src/punk/test.zig
    ensure_compiler
    ensure_cli_host
    sh test/golden.sh
    # P601 end to end: the View warning, through the compiler's report.
    sh test/view-deprecated.sh
    sh test/migration-history.sh
    # Fuzzing the translator, fmt, the fixes of `punk check --json`, and the
    # json package (a longer run with another seed on the schedule).
    sh test/fuzz.sh
}

run_hosts() {
    mkdir -p "$CARGO_TARGET_DIR"
    rustc --edition 2024 --test test/fuzz/query_ir.rs -o "$CARGO_TARGET_DIR/query-ir-fuzz"
    "$CARGO_TARGET_DIR/query-ir-fuzz"
    (cd platforms/cli/host && cargo test --locked)
    (cd platforms/server/host && cargo test --locked)
    (cd platforms/server/http && cargo test --locked)
    (cd platforms/server/postgres && cargo test --locked)
    (cd platforms/server/postgres && cargo build --locked --bin punk-render-query)
    zig build-exe -O ReleaseSmall src/punk/query_parity.zig -femit-bin="$CARGO_TARGET_DIR/query-parity"
    python3 - "$CARGO_TARGET_DIR/debug/punk-render-query" "$CARGO_TARGET_DIR/query-parity" <<'PY_RENDER_QUERY'
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

fixtures = Path("platforms/server/postgres/tests/fixtures")
expected = (fixtures / "query-ir-direct.tsv").read_bytes()
manifest = {
    "postgres_schema": json.loads((fixtures / "query-ir-direct-schema.json").read_bytes()),
    "postgres_query_ir": [line.split(b"\t", 1)[0].decode() for line in expected.splitlines()],
}
command = [sys.argv[1]]
actual = subprocess.run(command, input=json.dumps(manifest).encode(), capture_output=True, check=True)
if actual.stdout != expected:
    raise SystemExit(f"unexpected rendered query output: {actual.stdout!r}")
manifest["postgres_query_ir"].append('{"version":2}')
invalid = subprocess.run(command, input=json.dumps(manifest).encode(), capture_output=True)
if invalid.returncode == 0 or invalid.stdout or b"unsupported query IR version 2" not in invalid.stderr:
    raise SystemExit(f"expected version error without output: {invalid}")
def compare_app(app):
    record = json.loads(subprocess.check_output([sys.argv[2], app]))
    expected = "".join(
        f"{ir}\t{sql}\n" for ir, sql in zip(record["encodings"], record["sql"], strict=True)
    ).encode()
    actual = subprocess.run(command, input=record["manifest"].encode(), capture_output=True)
    if actual.returncode:
        raise SystemExit(f"{app}: {actual.stderr.decode(errors='replace')}")
    if actual.stdout != expected:
        raise SystemExit(f"{app}: SQL parity mismatch\nexpected {expected!r}\nactual {actual.stdout!r}")
    return len(record["sql"])

examples = sorted(Path("examples").rglob("capabilities.json"))
count = sum(compare_app(declared.with_name("Main.punk")) for declared in examples)
if not count:
    raise SystemExit("no example queries were checked")
print(f"Query IR parity: {count} queries across {len(examples)} example apps")

patches = sorted(Path("bench/agent/reference/punk").glob("*.patch"))
if not patches:
    raise SystemExit("no Punk benchmark references found")
baseline = Path("examples/tutorial/notes-users")
with tempfile.TemporaryDirectory(prefix="punk-query-parity-") as directory:
    for patch in patches:
        app = Path(directory) / patch.stem
        shutil.copytree(baseline, app, ignore=shutil.ignore_patterns("target", "zig-out", ".zig-cache"))
        subprocess.run(["git", "apply", str(patch.resolve())], cwd=app, check=True)
        count = compare_app(app / "src/Main.punk")
        print(f"Query IR parity: {count} queries in benchmark {patch.stem}")

PY_RENDER_QUERY
    (cd platforms/server/mongo && cargo test --locked)
    (cd platforms/tui/host && cargo test --locked)
    # The Element layer (ADR 0027): its layout rules, and the copies of its
    # modules in each UI platform.
    (cd platforms/ui/layout && cargo test --locked)
    sh test/ui/sync.sh
    ensure_compiler
    (cd test/server-abi && cargo test --locked)
}

run_examples() {
    ensure_compiler
    zig-out/bin/punk test examples/activity-codec/src/Main.punk
    # The server apps: ambit's spec against the punk shortener, on a key-value
    # store, on Postgres and on Mongo, and the notes kept apart by row-level
    # security.
    (cd examples/shortener/.punk/host && cargo test --locked)
    (cd examples/shortener-postgres/.punk/host && cargo test --locked)
    (cd examples/shortener-mongo/.punk/host && cargo test --locked)
    (cd examples/notes/.punk/host && cargo test --locked)
    (cd examples/todos/.punk/host && cargo test --locked)
    # The notes API of the tutorial (docs/tutorial), before and after its migration.
    zig-out/bin/punk check examples/tutorial/notes-v1/src/Main.punk
    (cd examples/tutorial/notes/.punk/host && PUNK="$root/zig-out/bin/punk" cargo test --locked)
    # The same API with users, signed in with JSON Web Tokens (punk-jwt, by URL).
    (cd examples/tutorial/notes-users/.punk/host && PUNK="$root/zig-out/bin/punk" cargo test --locked)
    # The agent benchmark (bench/agent) starts from that app: its reference
    # solutions must still apply to it (the full check is bench.py selftest).
    for patch in bench/agent/reference/punk/*.patch; do
        git apply --check --directory=examples/tutorial/notes-users "$patch"
    done
    # The terminal apps, on ambit's sim terminal: the counter, crossload's
    # library view and the catalog.
    (cd examples/counter/.punk/host && cargo test --locked)
    (cd examples/library/.punk/host && cargo test --locked)
    # A catalog that the program running it lists and copies (host commands).
    (cd examples/catalog/.punk/host && cargo test --locked)
    # An existing Rust binary embedding a punk TUI app (restart loop + PTY restore + offline build).
    embed_pin=$("$root/zig-out/bin/punk" --version | head -n 1)
    (cd examples/embed && PUNK="$root/zig-out/bin/punk" PUNK_VERSION_PIN="$embed_pin" cargo test --locked)
    embed_vendor=$(mktemp -d)
    embed_cargo_home=$(mktemp -d)
    sh tools/release/vendor-hosts.sh "$embed_vendor"
    embed_config=$(mktemp)
    sed "s|@vendor-crates@|$embed_vendor/crates|g" "$embed_vendor/sources.toml.in" > "$embed_config"
    (cd examples/embed && CARGO_HOME="$embed_cargo_home" PUNK="$root/zig-out/bin/punk" \
        PUNK_VERSION_PIN="$embed_pin" cargo build --locked --offline --config "$embed_config")
    rm -rf "$embed_vendor" "$embed_cargo_home" "$embed_config"
    # The Element conformance fixtures (test/ui), on the sim terminal.
    (cd test/ui/inputs/.punk/host && cargo test --locked)
    (cd test/ui/layout/.punk/host && cargo test --locked)
    (cd test/ui/commands/.punk/host && cargo test --locked)
    # The shopping list of the tutorial's terminal app.
    (cd examples/tutorial/shopping/.punk/host && PUNK="$root/zig-out/bin/punk" cargo test --locked)
}

run_new() {
    ensure_compiler
    ensure_cli_host
    # A new app per platform, made with `punk new`.
    sh test/new.sh
}

if [ $# -eq 0 ]; then
    set -- compiler hosts examples new
fi

for stage in "$@"; do
    case "$stage" in
        build) run_build ;;
        compiler) run_compiler ;;
        hosts) run_hosts ;;
        examples) run_examples ;;
        new) run_new ;;
        *)
            echo "Usage: sh test/ci.sh [build|compiler|hosts|examples|new]..." >&2
            exit 1
            ;;
    esac
done
