#!/bin/sh
# Run from the repository root after linux-gnu.sh. Use an empty disposable database
# and a separate existing app role. The server migrates the database and writes a row.
set -eu

work=$(cd "${1:?usage: sh bench/server-host/postgres-smoke.sh GNU_PROBE_DIRECTORY}" && pwd -P)
: "${DATABASE_OWNER_URL:?Set the disposable database owner URL}"
: "${DATABASE_URL:?Set the app role URL for the same disposable database}"
export DATABASE_OWNER_URL DATABASE_URL
root=$(pwd -P)
compiler=${PUNK:-"$root/zig-out/bin/punk"}
target=${CARGO_TARGET_DIR:-"$work/target"}
archive="$target/release/libprobe_postgres.a"
test -f "$archive"

smoke=$(mktemp -d "$work/postgres-smoke.XXXXXX")
export PUNK="$compiler"
sh tools/new/new.sh server --db postgres pg-smoke "$smoke/app"
cp test/fixtures/postgres-smoke/punk.toml "$smoke/app/punk.toml"
cp test/fixtures/postgres-smoke/src/Main.punk "$smoke/app/src/Main.punk"
(
    cd "$smoke/app"
    "$compiler" check --schema src/Main.punk
    "$compiler" build --target=x64glibc --output="$smoke/libapp.a" src/Main.punk
)
python3 bench/server-host/prepare.py --app-data-only postgres "$smoke/app" "$smoke"
cc -c "$smoke/app-data.c" -o "$smoke/app-data.o"
cc -Wl,--gc-sections -o "$smoke/server" "$smoke/app-data.o" -Wl,--start-group \
    "$archive" "$smoke/libapp.a" -Wl,--end-group -ldl -lpthread -lm

port=${PORT:-48133}
HOST=127.0.0.1 PORT="$port" "$smoke/server" >"$smoke/server.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
base="http://127.0.0.1:$port"
curl --retry 5 --retry-connrefused -fsS "$base/health"
grep -F 'applied version 1 of schema.sql' "$smoke/server.log"
test "$(curl -fsS "$base/items")" = '[]'
status=$(curl -fsS -o "$smoke/created.json" -w '%{http_code}' \
    -X POST "$base/items" -d '{"name":"first"}')
test "$status" = 201
id=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <"$smoke/created.json")
curl -fsS "$base/items/$id" | python3 -c 'import json, sys; assert json.load(sys.stdin)["name"] == "first"'
test "$(psql -X -v ON_ERROR_STOP=1 -At "$DATABASE_OWNER_URL" -c 'SELECT name FROM items')" = first
echo "Postgres migration and HTTP insert/read passed. Server log: $smoke/server.log"
