#!/bin/sh
# Run from the repository root. With PUNK_SMOKE_MUSL=1, build the native ARM64
# host archive first. Otherwise reuse the archive from linux-gnu.sh. Use an empty database
# and a separate existing app role. The server migrates the database and writes a row.
set -eu

work=$(cd "${1:?usage: sh bench/server-host/postgres-smoke.sh OUTPUT_DIRECTORY}" && pwd -P)
: "${DATABASE_OWNER_URL:?Set the disposable database owner URL}"
: "${DATABASE_URL:?Set the app role URL for the same disposable database}"
export DATABASE_OWNER_URL DATABASE_URL
root=$(pwd -P)
compiler=${PUNK:-"$root/zig-out/bin/punk"}
target=${CARGO_TARGET_DIR:-"$work/target"}
mkdir -p "$target"
CARGO_TARGET_DIR=$(cd "$target" && pwd -P)
export CARGO_TARGET_DIR
archive="$CARGO_TARGET_DIR/release/libprobe_postgres.a"
app_target=x64glibc
if [ "${PUNK_SMOKE_MUSL:-0}" = 1 ]; then
    test "$(uname -s):$(uname -m)" = Linux:aarch64
    triple=aarch64-unknown-linux-musl
    app_target=arm64musl
    archive="$CARGO_TARGET_DIR/$triple/release/libpg_smoke.a"
fi

smoke=$(mktemp -d "$work/postgres-smoke.XXXXXX")
export PUNK="$compiler"
sh tools/new/new.sh server --db postgres pg-smoke "$smoke/app"
cp test/fixtures/postgres-smoke/punk.toml "$smoke/app/punk.toml"
cp test/fixtures/postgres-smoke/src/Main.punk "$smoke/app/src/Main.punk"
if [ "$app_target" = arm64musl ]; then
    python3 bench/server-host/prepare.py postgres "$smoke/app" "$smoke/host"
    zig=$(command -v zig)
    cat >"$smoke/musl-cc" <<EOF
#!/bin/sh
exec "$zig" cc -target aarch64-linux-musl "\$@"
EOF
    chmod +x "$smoke/musl-cc"
    (
        cd "$smoke/host"
        rustup target add "$triple"
        CC_aarch64_unknown_linux_musl="$smoke/musl-cc" CRATE_CC_NO_DEFAULTS=1 \
            CFLAGS_aarch64_unknown_linux_musl='-O3 -fPIC -fno-sanitize=all' \
            cargo build --release --locked --target "$triple" --lib
        rustc --print sysroot >"$smoke/sysroot"
    )
    unwind="$(cat "$smoke/sysroot")/lib/rustlib/$triple/lib/self-contained/libunwind.a"
    export PUNK_PREBUILT_SERVER_HOSTS="$smoke/bundle"
    bundle="$PUNK_PREBUILT_SERVER_HOSTS/arm64musl/postgres"
    mkdir -p "$bundle"
    cp "$archive" "$bundle/build.a"
    cp "$unwind" "$bundle/libunwind.a"

    test_app="$smoke/test-app"
    sh tools/new/new.sh server --db postgres probe-postgres "$test_app"
    python3 bench/server-host/prepare.py --test-host postgres "$test_app" "$smoke/test-host"
    test_target="$CARGO_TARGET_DIR/prebuilt-server-tests"
    (
        cd "$smoke/test-host"
        CARGO_TARGET_DIR="$test_target" CC_aarch64_unknown_linux_musl="$smoke/musl-cc" \
            CRATE_CC_NO_DEFAULTS=1 CFLAGS_aarch64_unknown_linux_musl='-O3 -fPIC -fno-sanitize=all' \
            cargo build --release --locked --target "$triple" --lib --features punk-server/sim
    )
    cp "$test_target/$triple/release/libprobe_postgres.a" "$bundle/test.a"
    (
        cd "$test_app"
        PATH="$(dirname "$zig"):/usr/bin:/bin" PUNK_TEST_POSTGRES="$DATABASE_OWNER_URL" \
            PUNK_REQUIRE_POSTGRES=1 "$compiler" test
    )
    (cd "$smoke/app" && PATH="$(dirname "$zig"):/usr/bin:/bin" "$compiler" build)
    cp "$smoke/app/build/pg-smoke" "$smoke/server"
else
    (
        cd "$smoke/app"
        "$compiler" check --schema src/Main.punk
        "$compiler" build --target="$app_target" --output="$smoke/libapp.a" src/Main.punk
    )
    test -f "$archive"
    set -- cc -Wl,--gc-sections -o "$smoke/server" "$smoke/app-data.o" -Wl,--start-group \
        "$archive" "$smoke/libapp.a" -Wl,--end-group -ldl -lpthread -lm
    python3 bench/server-host/prepare.py --app-data-only postgres "$smoke/app" "$smoke"
    "$1" -c "$smoke/app-data.c" -o "$smoke/app-data.o"
    "$@"
fi

port=${PORT:-48133}
if [ "${PUNK_SMOKE_IMAGE:-0}" = 1 ]; then
    test "$app_target" = arm64musl
    # Keep the generated runtime stage and supply the executable from this probe.
    # Its original build stage is the Cargo baseline.
    mkdir "$smoke/image"
    cp "$smoke/server" "$smoke/image/pg-smoke"
    awk '/^FROM .*distroless/ { runtime = 1 } runtime { print }' "$smoke/app/Dockerfile" |
        sed 's/^COPY --from=build \/pg-smoke /COPY pg-smoke /' >"$smoke/image/Dockerfile"
    docker build --iidfile "$smoke/image-id" "$smoke/image"
    image=$(cat "$smoke/image-id")
    test "$(docker image inspect --format '{{.Config.User}}' "$image")" = nonroot
    # Linux host networking keeps the disposable database and HTTP on loopback.
    container=$(docker run --detach --network host -e HOST=127.0.0.1 -e PORT="$port" \
        -e DATABASE_OWNER_URL -e DATABASE_URL "$image")
    trap 'docker rm -f "$container" >/dev/null' EXIT
else
    HOST=127.0.0.1 PORT="$port" "$smoke/server" >"$smoke/server.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
fi
base="http://127.0.0.1:$port"
health_status=0
curl --retry 5 --retry-connrefused -fsS "$base/health" || health_status=$?
if [ "${PUNK_SMOKE_IMAGE:-0}" = 1 ]; then
    docker logs "$container" >"$smoke/server.log" 2>&1
fi
if [ "$health_status" -ne 0 ]; then
    cat "$smoke/server.log" >&2
    exit "$health_status"
fi
if [ "$app_target" = arm64musl ] && grep -F 'lockdown:' "$smoke/server.log"; then
    if [ "${PUNK_SMOKE_ALLOW_LANDLOCK_V8:-0}" != 1 ] ||
        ! grep -F 'effective_abi: V8, kernel_abi: None }) is older than V9; system calls are locked' "$smoke/server.log"; then
        echo "The native ARM smoke requires full lockdown." >&2
        exit 1
    fi
    echo "Landlock V9 is unavailable on this runner; full lockdown remains unverified." >&2
fi
grep -F 'applied version 1 of schema.sql' "$smoke/server.log"
test "$(curl -fsS "$base/items")" = '[]'
status=$(curl -fsS -o "$smoke/created.json" -w '%{http_code}' \
    -X POST "$base/items" -d '{"name":"first"}')
test "$status" = 201
id=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <"$smoke/created.json")
curl -fsS "$base/items/$id" | python3 -c 'import json, sys; assert json.load(sys.stdin)["name"] == "first"'
test "$(psql -X -v ON_ERROR_STOP=1 -At "$DATABASE_OWNER_URL" -c 'SELECT name FROM items')" = first
test "$(psql -X -v ON_ERROR_STOP=1 -At "$DATABASE_URL" -c \
    "SELECT has_table_privilege(current_user, 'items', 'DELETE')")" = f
echo "Postgres migration and HTTP insert/read passed. Server log: $smoke/server.log"
