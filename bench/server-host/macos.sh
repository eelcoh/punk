#!/bin/sh
# Run from the checkout root with Zig, Xcode command-line tools and pinned Rust.
set -eu

if [ "$(uname -s):$(uname -m)" != Darwin:arm64 ]; then
    echo "This probe requires Apple Silicon macOS." >&2
    exit 1
fi

work=${1:?usage: sh bench/server-host/macos.sh NEW_OUTPUT_DIRECTORY}
mkdir "$work"
work=$(cd "$work" && pwd -P)
export PUNK=${PUNK:-"$PWD/zig-out/bin/punk"}
target=${CARGO_TARGET_DIR:-"$work/target"}
mkdir -p "$target"
CARGO_TARGET_DIR=$(cd "$target" && pwd -P)
export CARGO_TARGET_DIR

elapsed() {
    python3 -c 'import sys,time; print(f"{sys.argv[1]}: {(time.monotonic_ns() - int(sys.argv[2])) / 1e9:.3f} s")' "$@"
}

for variant in http postgres; do
    app="$work/$variant"
    host="$work/host-$variant"
    set -- server
    if [ "$variant" = postgres ]; then set -- "$@" --db postgres; fi
    sh tools/new/new.sh "$@" "probe-$variant" "$app"
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    (cd "$app" && "$PUNK" check --schema src/Main.punk)
    (cd "$app/.punk/host" && cargo build --release --locked)
    elapsed "$variant Cargo application build" "$start"
    python3 bench/server-host/prepare.py "$variant" "$app" "$host"
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    if ! (cd "$host" && cargo rustc --release --locked --lib -- --print native-static-libs) >"$host/rustc.log" 2>&1; then
        cat "$host/rustc.log" >&2
        exit 1
    fi
    elapsed "$variant reusable host build" "$start"
    # rustc prints linker arguments as whitespace-separated flags.
    libs=$(sed -n 's/^note: native-static-libs: //p' "$host/rustc.log")
    if [ -z "$libs" ]; then
        cat "$host/rustc.log" >&2
        exit 1
    fi
    set -f
    set -- $libs
    set +f
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    (cd "$app" && "$PUNK" check --schema src/Main.punk)
    python3 bench/server-host/prepare.py --app-data-only "$variant" "$app" "$host"
    (cd "$app" && "$PUNK" build --target=arm64mac --output="$host/libapp.a" src/Main.punk)
    cc -c "$host/app-data.c" -o "$host/app-data.o"
    binary="$work/prebuilt-$variant"
    cc -Wl,-dead_strip -o "$binary" "$host/app-data.o" \
        "$CARGO_TARGET_DIR/release/libprobe_$variant.a" "$host/libapp.a" "$@"
    elapsed "$variant application build with reusable host" "$start"
    strip -x -o "$work/cargo-$variant.stripped" "$CARGO_TARGET_DIR/release/probe-$variant"
    strip -x -o "$binary.stripped" "$binary"
    wc -c "$work/cargo-$variant.stripped" "$binary.stripped"

    archive="$host/libhost.a"
    cp "$CARGO_TARGET_DIR/release/libprobe_$variant.a" "$archive"
    if cc -Wl,-dead_strip -o "$binary.missing-data" "$archive" "$host/libapp.a" "$@" \
        2>"$host/missing-data.log"; then
        echo "$variant linked without mandatory app data" >&2
        exit 1
    fi
    for symbol in capabilities schema; do
        case "$variant:$symbol" in
            http:schema) continue ;;
        esac
        grep -F "_punk_app_$symbol" "$host/missing-data.log"
        sed "s/^const char punk_app_${symbol}\[\] = .*/const char punk_app_${symbol}[] = {0};/" \
            "$host/app-data.c" >"$host/empty-$symbol.c"
        cc -c "$host/empty-$symbol.c" -o "$host/empty-$symbol.o"
        cc -Wl,-dead_strip -o "$binary.empty-$symbol" "$host/empty-$symbol.o" \
            "$archive" "$host/libapp.a" "$@"
        status=0
        "$binary.empty-$symbol" 2>"$host/empty-$symbol.log" || status=$?
        test "$status" -eq 1
        case "$symbol" in
            capabilities) filename=capabilities.json ;;
            schema) filename=schema.sql ;;
        esac
        grep -Fx "missing linked app data: $filename" "$host/empty-$symbol.log"
    done

    test_host="$work/test-host-$variant"
    python3 bench/server-host/prepare.py --test-host "$variant" "$app" "$test_host"
    if ! (cd "$test_host" &&
        cargo rustc --release --locked --lib --features punk-server/sim -- --print native-static-libs) \
        >"$test_host/rustc.log" 2>&1; then
        cat "$test_host/rustc.log" >&2
        exit 1
    fi
    test_libs=$(sed -n 's/^note: native-static-libs: //p' "$test_host/rustc.log")
    test -n "$test_libs"
    set -f
    set -- $test_libs
    set +f
    cc -Wl,-dead_strip -o "$work/test-$variant" "$host/app-data.o" \
        "$CARGO_TARGET_DIR/release/libprobe_$variant.a" "$host/libapp.a" "$@"
    if [ "$variant" = http ]; then
        PATH=/usr/bin:/bin "$work/test-http"
        echo "Apple Silicon HTTP Punk tests passed with a prebuilt test host."
    fi

    # The test archive uses the same Cargo crate name as the runtime archive.
    # Relink the runtime fixture from the saved runtime archive.
    if [ "$variant" = postgres ] && [ -n "${PUNK_MACOS_POSTGRES_BIN:-}" ]; then
        cp test/fixtures/postgres-smoke/punk.toml "$app/punk.toml"
        cp test/fixtures/postgres-smoke/src/Main.punk "$app/src/Main.punk"
        (
            cd "$app"
            "$PUNK" check --schema src/Main.punk
            "$PUNK" build --target=arm64mac --output="$host/libsmoke.a" src/Main.punk
        )
        python3 bench/server-host/prepare.py --app-data-only postgres "$app" "$host"
        cc -c "$host/app-data.c" -o "$host/app-data.o"
        set -f
        set -- $libs
        set +f
        cc -Wl,-dead_strip -o "$work/postgres-smoke" "$host/app-data.o" \
            "$archive" "$host/libsmoke.a" "$@"
    fi

done

port=${PORT:-48133}
HOST=127.0.0.1 PORT="$port" "$work/prebuilt-http.stripped" >"$work/http.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
body=$(curl --retry 5 --retry-connrefused -fsS "http://127.0.0.1:$port/hello") ||
    { cat "$work/http.log" >&2; exit 1; }
test "$body" = '{"hello":"world"}'
echo "Apple Silicon HTTP smoke passed."

if [ -n "${PUNK_MACOS_POSTGRES_BIN:-}" ]; then
    pg="$PUNK_MACOS_POSTGRES_BIN"
    db_port=${PUNK_MACOS_POSTGRES_PORT:-48132}
    "$pg/initdb" -D "$work/db" -U smoke_owner -A trust --no-locale -E UTF8
    "$pg/pg_ctl" -D "$work/db" -l "$work/db.log" \
        -o "-h 127.0.0.1 -p $db_port -k /tmp" -w start
    stop_postgres() {
        "$pg/pg_ctl" -D "$work/db" -m fast -w stop >/dev/null
    }
    trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; stop_postgres' EXIT
    "$pg/psql" -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$db_port" -U smoke_owner -d postgres \
        -c 'CREATE ROLE smoke_app LOGIN' -c 'CREATE DATABASE smoke'
    owner_url="postgres://smoke_owner@127.0.0.1:$db_port/smoke?sslmode=disable"
    app_url="postgres://smoke_app@127.0.0.1:$db_port/smoke?sslmode=disable"
    PATH=/usr/bin:/bin PUNK_TEST_POSTGRES="$owner_url" PUNK_REQUIRE_POSTGRES=1 "$work/test-postgres"
    echo "Apple Silicon Postgres Punk tests passed with a prebuilt test host."
    smoke_port=$((port + 1))
    HOST=127.0.0.1 PORT="$smoke_port" DATABASE_OWNER_URL="$owner_url" DATABASE_URL="$app_url" \
        "$work/postgres-smoke" >"$work/postgres.log" 2>&1 &
    postgres_pid=$!
    trap 'kill "$pid" "$postgres_pid" 2>/dev/null || true; wait "$pid" "$postgres_pid" 2>/dev/null || true; stop_postgres' EXIT
    base="http://127.0.0.1:$smoke_port"
    curl --retry 5 --retry-connrefused -fsS "$base/health" ||
        { cat "$work/postgres.log" >&2; exit 1; }
    grep -F 'applied version 1 of schema.sql' "$work/postgres.log"
    test "$(curl -fsS "$base/items")" = '[]'
    status=$(curl -fsS -o "$work/item.json" -w '%{http_code}' \
        -X POST "$base/items" -d '{"name":"first"}')
    test "$status" = 201
    id=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <"$work/item.json")
    curl -fsS "$base/items/$id" | python3 -c 'import json, sys; assert json.load(sys.stdin)["name"] == "first"'
    test "$("$pg/psql" -X -v ON_ERROR_STOP=1 -At "$owner_url" -c 'SELECT name FROM items')" = first
    echo "Apple Silicon Postgres migration and HTTP insert/read passed."
fi
