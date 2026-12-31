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
    python3 -I test/composite-keys.py zig-out/bin/punk
    # The README's samples are copies of checked files, and its app runs.
    sh test/readme.sh
    # `punk check` on a module of an app checks the app (#342).
    sh test/check-module.sh
    # Modules in folders of an app, with every command (#672).
    sh test/nested-modules.sh
    # Workspace discovery, libs/, and P801-P805 validation (ADR 0032, #556).
    sh test/workspace.sh
    sh test/check-all-errors.sh
    sh test/constraints.sh
    # `Maybe` where a `Result` is needed (ADR 0037).
    sh test/maybe.sh
    sh test/fresh-names.sh
    # The arity from the types (#432), with its switch on.
    sh test/infer-arity.sh
    # ... which changes no program that Roc accepts without it, and doesn't
    # depend on the order of the definitions or the files.
    sh test/infer-arity-corpus.sh
    sh test/punk-fix.sh
    # Every project here is written for this release (#507).
    sh test/fix-check.sh
    # ... and every host links its app as the template of `punk new` does (#585).
    sh test/host-link.sh
    # A text module as WebAssembly, called from Node (ADR 0007).
    sh test/text-module.sh
    # An Element app in headless Chrome, through the fixed DOM shim (#297).
    sh test/browser.sh
    # The tutorial's web page: its expect tests (browser.sh clicks through it).
    (cd examples/tutorial/bookshelf && "$root/zig-out/bin/punk" test)
    # The markdown package (#366): its tests, and the example that uses it
    # (browser.sh draws it).
    (cd test/markdown && "$root/zig-out/bin/punk" test)
    # ... and hostile input within a time budget, as a built program (a live
    # preview reparses on every key): it prints "slow" for one over budget.
    (cd test/markdown && "$root/zig-out/bin/punk" build > /dev/null && ./build/markdown-tests > build/timings.txt) || { echo "ci.sh: test/markdown didn't build or run"; exit 1; }
    cat test/markdown/build/timings.txt
    if grep -q '^slow' test/markdown/build/timings.txt; then echo "ci.sh: the markdown package took too long on hostile input"; exit 1; fi
    (cd examples/markdown-preview && "$root/zig-out/bin/punk" test)
    sh test/capabilities-place.sh
    sh test/broken-module.sh
    # Roc bugs punk works around must still crash Roc; a sync that fixes
    # one fails here, so the workaround can go (#439).
    sh test/roc-known-failing.sh
    # ... and a crash doesn't hide the errors of the program (#615).
    sh test/compiler-crash.sh
    # `punk repl`'s engine, `libexec/punk repl --json` (ADR 0033): a Roc
    # sync that changes the REPL session fails here before it is pinned.
    python3 -I test/repl-engine.py zig-out
    # `punk repl` itself, driven over stdin.
    python3 -I test/repl.py zig-out
    # Every project again with its imports re-aliased and its main module
    # split: names must mean the same (ADR 0029 section 9).
    python3 -I test/conformance.py zig-out/bin/punk
    # Checked arithmetic, traps, shifts, and exact conversions across every width (#548).
    python3 -I test/int-widths.py zig-out/bin/punk
    # Strict arithmetic (#511, ADR 0036): the report, P107 and [arithmetic].
    python3 -I test/arithmetic.py zig-out/bin/punk
    # punk's own type checker in shadow (#355): it must agree with Roc on
    # every program here and on the conformance variants above (#456), and
    # find the errors in test/infer/fail/.
    python3 -I test/infer-shadow.py zig-out
    # Its weekly record (.github/workflows/infer-shadow-record.yml).
    python3 -I .github/scripts/infer_shadow_record.py self-test
    # The board sync (.github/workflows/project.yml): which issues a PR moves.
    python3 -I -m unittest discover -s .github/scripts -p 'test_*.py'
    sh test/migration-history.sh
    # Fuzz the translator, formatter, fixes, JSON package and Postgres query IR.
    sh test/fuzz.sh
}

test_http_secret_headers() (
    umask 077
    certs=$(mktemp -d)
    trap 'rm -rf "$certs"' EXIT
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -days 2 -subj '/CN=punk HTTP loopback test CA' \
        -addext "basicConstraints=critical,CA:TRUE" \
        -keyout "$certs/ca.key" -out "$certs/ca.pem"
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj '/CN=127.0.0.1' -keyout "$certs/server.key" -out "$certs/server.csr"
    printf '%s\n' 'subjectAltName=IP:127.0.0.1' 'extendedKeyUsage=serverAuth' > "$certs/server.ext"
    openssl x509 -req -in "$certs/server.csr" -CA "$certs/ca.pem" \
        -CAkey "$certs/ca.key" -CAcreateserial -days 2 -extfile "$certs/server.ext" \
        -out "$certs/server.pem"
    # Give the test PEM through stdin to keep the HTTP crate free of filesystem and environment APIs.
    cat "$certs/ca.pem" "$certs/server.pem" "$certs/server.key" > "$certs/test.pem"
    cargo test --locked --manifest-path platforms/server/http/Cargo.toml \
        sends_the_credential_to_the_authorized_https_receiver_and_redacts_errors -- --ignored < "$certs/test.pem"
)

run_hosts() {
    mkdir -p "$CARGO_TARGET_DIR"
    (cd platforms/cli/host && cargo test --locked)
    (cd platforms/server/host && cargo test --locked)
    (cd platforms/server/telemetry && cargo test --locked)
    (cd platforms/server/telemetry-runtime && cargo test --locked)
    (cd platforms/server/telemetry-tracing && cargo test --locked)
    sh test/telemetry-collector.sh
    (cd platforms/server/http && cargo test --locked)
    test_http_secret_headers
    (cd platforms/server/postgres && cargo test --locked)
    ensure_compiler
    zig build-exe -O ReleaseSmall src/punk/query_parity.zig -femit-bin="$CARGO_TARGET_DIR/query-parity"
    python3 test/query-parity.py "$root/zig-out/libexec/punk-render-query" "$CARGO_TARGET_DIR/query-parity" "$root/zig-out/bin/punk"
    (cd platforms/server/mongo && cargo test --locked)
    (cd platforms/tui/host && cargo test --locked)
    # The wasm hosts' allocator, natively (heap.rs).
    (cd platforms/text/host && cargo test --locked)
    (cd platforms/browser/host && cargo test --locked)
    # The Element layer (ADR 0027): its layout rules, and the copies of its
    # modules in each UI platform.
    (cd platforms/ui/layout && cargo test --locked)
    sh test/ui/sync.sh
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
    (cd examples/memberships && PUNK="$root/zig-out/bin/punk" "$root/zig-out/bin/punk" test)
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
    # Functional smoke only: shared-runner timings are not performance evidence.
    python3 bench/telemetry-noop/run.py --smoke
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
    (cd test/ui/radio/.punk/host && cargo test --locked)
    (cd test/ui/region/.punk/host && cargo test --locked)
    (cd test/ui/layout/.punk/host && cargo test --locked)
    (cd test/ui/commands/.punk/host && cargo test --locked)
    (cd test/ui/nested-edit/.punk/host && cargo test --locked)
    (cd test/ui/text-inputs/.punk/host && cargo test --locked)
    (cd test/ui/styling/.punk/host && cargo test --locked)
    (cd test/ui/links/.punk/host && cargo test --locked)
    (cd test/ui/time/.punk/host && cargo test --locked)
    (cd test/ui/time && "$root/zig-out/bin/punk" test src/Main.punk)
    # The shopping list of the tutorial's terminal app.
    (cd examples/tutorial/shopping/.punk/host && PUNK="$root/zig-out/bin/punk" cargo test --locked)
}

run_new() {
    ensure_compiler
    ensure_cli_host
    # A new app per platform, made with `punk new`.
    sh test/new.sh
    # A workspace, from the root and from each member (ADR 0032, #557).
    sh test/new-workspace.sh
    python3 test/health.py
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
