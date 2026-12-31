#!/bin/sh
# Local Cloud Run contract check for `punk new server --db postgres` (#538).
#
# Scaffolds a Postgres app, builds the unmodified generated Dockerfile against a
# packed archive of this checkout, and runs the distroless image with Cloud Run
# settings that work today:
#   - `--read-only` root filesystem
#   - non-root runtime user (image `USER nonroot`, verified via `docker top`)
#   - no shell inside the image
#   - non-default `PORT=9090`
#   - TLS (`sslmode=verify-full` + `DATABASE_CA`) to Postgres 16
#   - Cloud SQL-style Unix socket (`/cloudsql/proj:reg:inst/.s.PGSQL.5432`)
#     under Lockdown (`Grant::UnixSocket`)
#   - host-owned `/livez` and `/readyz` probes (200, empty body)
#   - HTTP CRUD smoke check (over both TLS TCP and Unix socket)
#   - graceful SIGTERM drain during an in-flight request (200 response, exit 0)
#   - workspace server container (`punk new workspace`, #581): root build
#     context, `/livez` + contract endpoint, and cache isolation for sibling
#     apps, unused `libs/`, `infra/`, and `tools/`
#
#   - Cloud Logging JSON lines with severity, timestamp and no ANSI escapes (#546)
#
# Run from the repo root after `zig build` and `sh test/setup.sh`. Needs docker,
# curl, openssl, and python3.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
test -x "$punk" || { echo "cloudrun-local.sh: run 'zig build' first" >&2; exit 1; }
command -v docker > /dev/null 2>&1 || { echo "cloudrun-local.sh: docker is required" >&2; exit 1; }
command -v curl > /dev/null 2>&1 || { echo "cloudrun-local.sh: curl is required" >&2; exit 1; }
command -v openssl > /dev/null 2>&1 || { echo "cloudrun-local.sh: openssl is required" >&2; exit 1; }
command -v python3 > /dev/null 2>&1 || { echo "cloudrun-local.sh: python3 is required" >&2; exit 1; }
git -C "$root" describe --tags --abbrev=0 > /dev/null 2>&1 || {
    echo "cloudrun-local.sh: git tag history is required (run 'git fetch --tags --unshallow' on shallow clones)" >&2
    exit 1
}

. "$root/test/lib/container-helpers.sh"

run_id="$$"
net="punk-cloudrun-$run_id"
pg_db="punk-cloudrun-db-$run_id"
pg_app="punk-cloudrun-app-$run_id"
pg_app_unix="punk-cloudrun-unix-$run_id"
pg_image="punk-ci-cloudrun:$run_id"
ws_app="punk-cloudrun-ws-$run_id"
ws_image="punk-ci-cloudrun-ws:$run_id"
work=$(mktemp -d)
archive=""

cleanup() {
    docker rm -f "$pg_app" "$pg_app_unix" "$pg_db" "$ws_app" > /dev/null 2>&1 || true
    docker network rm "$net" > /dev/null 2>&1 || true
    docker rmi -f "$pg_image" "$ws_image" > /dev/null 2>&1 || true
    if [ -n "$archive" ]; then rm -f "$archive"; fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

echo "=== Packing punk archive for Cloud Run container build ==="
archive_rel=$(sh "$root/tools/release/package.sh" "v0.0.0-cloudrun-$run_id")
archive="$root/$archive_rel"
test -f "$archive" || { echo "cloudrun-local.sh: package.sh did not produce $archive" >&2; exit 1; }

docker network create "$net" > /dev/null

check_empty_probe() {
    base=$1
    path=$2
    body_file="$work/probe.body"
    code=$(curl -sS -o "$body_file" -w '%{http_code}' "$base$path")
    size=$(wc -c < "$body_file" | tr -d ' ')
    if [ "$code" != "200" ] || [ "$size" != "0" ]; then
        echo "cloudrun-local.sh: FAIL: GET $path expected 200 with empty body, got $code ($size bytes)" >&2
        exit 1
    fi
    echo "ok   probe: GET $path -> 200 (empty body)"
}

echo "=== 1. Building Postgres container from punk new server --db postgres ==="
env -C "$work" "$punk" new server --db postgres cloudrun-smoke
app_dir="$work/cloudrun-smoke"
cp "$root/test/fixtures/postgres-smoke/punk.toml" "$app_dir/punk.toml"
cp "$root/test/fixtures/postgres-smoke/src/Main.punk" "$app_dir/src/Main.punk"
"$punk" fmt "$app_dir/src/Main.punk"
"$punk" check --schema "$app_dir/src/Main.punk"
"$punk" check "$app_dir/src/Main.punk"
stage_platforms_in_context "$root" "$app_dir" postgres "$archive"
docker build --build-arg PUNK_ARCHIVE=punk-ci.tar.gz -t "$pg_image" "$app_dir"
check_image "$pg_image" cloudrun

echo "=== 2. Starting Postgres 16 with required TLS (verify-full) and Cloud SQL Unix socket ==="
mkdir -p "$work/cloudsql/proj:reg:inst"
chmod 0777 "$work/cloudsql" "$work/cloudsql/proj:reg:inst"
docker run -d --name "$pg_db" --network "$net" \
    --mount "type=bind,source=$work/cloudsql,target=/cloudsql" \
    -e POSTGRES_USER=smoke_owner \
    -e POSTGRES_PASSWORD=owner-secret \
    -e POSTGRES_DB=smoke \
    "$POSTGRES_IMAGE" \
    -c "unix_socket_directories=/var/run/postgresql,/cloudsql/proj:reg:inst" > /dev/null
pg_ready=no
for _ in $(seq 60); do
    if docker exec "$pg_db" pg_isready -h 127.0.0.1 -U smoke_owner -d smoke > /dev/null 2>&1; then
        pg_ready=yes
        break
    fi
    sleep 1
done
[ "$pg_ready" = yes ] || { echo "cloudrun-local.sh: Postgres did not become ready" >&2; docker logs "$pg_db" >&2 || true; exit 1; }
docker exec "$pg_db" psql -U smoke_owner -d smoke \
    -c "CREATE ROLE smoke_app LOGIN PASSWORD 'app-secret'" > /dev/null

certs="$work/certs"
mkdir -p "$certs/server"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
    -days 2 -subj "/CN=cloudrun smoke CA" \
    -keyout "$certs/ca.key" -out "$certs/ca.pem" 2> /dev/null
printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$pg_db" > "$certs/server.ext"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
    -subj "/CN=$pg_db" -keyout "$certs/server/server.key" -out "$certs/server.csr" 2> /dev/null
openssl x509 -req -in "$certs/server.csr" -CA "$certs/ca.pem" -CAkey "$certs/ca.key" -CAcreateserial \
    -days 2 -extfile "$certs/server.ext" -out "$certs/server/server.pem" 2> /dev/null

docker cp "$certs/server" "$pg_db:/tmp/cr-tls"
docker exec -u 0 "$pg_db" sh -eu -c '
    mv /tmp/cr-tls "$PGDATA/cr-tls"
    chown -R postgres:postgres "$PGDATA/cr-tls"
    chmod 600 "$PGDATA/cr-tls/server.key"
    {
        echo "hostssl smoke all all scram-sha-256"
        echo "hostnossl smoke all all reject"
        cat "$PGDATA/pg_hba.conf"
    } > "$PGDATA/pg_hba.conf.new"
    mv "$PGDATA/pg_hba.conf.new" "$PGDATA/pg_hba.conf"
'
pg_sql() { docker exec "$pg_db" psql -v ON_ERROR_STOP=1 -U smoke_owner -d smoke "$@"; }
pg_sql -c "ALTER SYSTEM SET ssl_cert_file = 'cr-tls/server.pem'" \
    -c "ALTER SYSTEM SET ssl_key_file = 'cr-tls/server.key'" \
    -c "ALTER SYSTEM SET ssl = on" -c "SELECT pg_reload_conf()" > /dev/null
for _ in $(seq 30); do
    [ "$(pg_sql -Atc 'SHOW ssl')" = on ] && break
    sleep 1
done
[ "$(pg_sql -Atc 'SHOW ssl')" = on ]

echo "=== 3. Running container like Cloud Run (--read-only, non-root, PORT=9090, TLS) ==="
DATABASE_CA=$(openssl base64 -A -in "$certs/ca.pem")
export DATABASE_CA
docker run -d --name "$pg_app" --network "$net" \
    --read-only \
    -p 127.0.0.1:0:9090 \
    -e PORT=9090 \
    -e LOG_FORMAT=json \
    -e DATABASE_CA \
    -e "DATABASE_OWNER_URL=postgres://smoke_owner:owner-secret@$pg_db/smoke?sslmode=verify-full" \
    -e "DATABASE_URL=postgres://smoke_app:app-secret@$pg_db/smoke?sslmode=verify-full" \
    "$pg_image" > /dev/null
unset DATABASE_CA

host_port=$(docker port "$pg_app" 9090/tcp | head -n 1 | awk -F: '{ print $NF }')
base="http://127.0.0.1:$host_port"

wait_for_http "$pg_app" "$base/readyz" cloudrun
check_running_nonroot "$pg_app" cloudrun
check_empty_probe "$base" /livez
check_empty_probe "$base" /readyz

echo "=== 4. Running HTTP CRUD checks over PORT=9090 + TLS ==="
run_http_smoke "$base" cloudrun

echo "=== 5. Running container over Cloud SQL-style Unix socket under Lockdown ==="
test -S "$work/cloudsql/proj:reg:inst/.s.PGSQL.5432" || {
    echo "cloudrun-local.sh: Postgres Unix socket missing at /cloudsql/proj:reg:inst/.s.PGSQL.5432" >&2
    exit 1
}
pg_sql -c 'TRUNCATE items' > /dev/null
docker run -d --name "$pg_app_unix" \
    --read-only \
    --mount "type=bind,source=$work/cloudsql,target=/cloudsql" \
    -p 127.0.0.1:0:9090 \
    -e PORT=9090 \
    -e LOG_FORMAT=json \
    -e "DATABASE_OWNER_URL=postgres://smoke_owner:owner-secret@/smoke?host=/cloudsql/proj:reg:inst" \
    -e "DATABASE_URL=postgres://smoke_app:app-secret@/smoke?host=/cloudsql/proj:reg:inst" \
    "$pg_image" > /dev/null

unix_port=$(docker port "$pg_app_unix" 9090/tcp | head -n 1 | awk -F: '{ print $NF }')
unix_base="http://127.0.0.1:$unix_port"

wait_for_http "$pg_app_unix" "$unix_base/readyz" cloudrun-unix
check_running_nonroot "$pg_app_unix" cloudrun-unix
check_empty_probe "$unix_base" /livez
check_empty_probe "$unix_base" /readyz
run_http_smoke "$unix_base" cloudrun-unix

echo "=== 6. Verifying graceful SIGTERM drain during an in-flight request ==="
check_sigterm_drain "$pg_app_unix" "$unix_port" cloudrun-unix

echo "=== 7. Building and running workspace server container from workspace root (#581) ==="
env -C "$work" "$punk" new workspace pool
ws_dir="$work/pool"
stage_platforms_in_context "$root" "$ws_dir/apps/server" http "$archive" "$ws_dir"
DOCKER_BUILDKIT=1 docker build --progress=plain \
    --build-arg PUNK_ARCHIVE=punk-ci.tar.gz \
    -f "$ws_dir/apps/server/Dockerfile" \
    -t "$ws_image" "$ws_dir"
check_image "$ws_image" workspace

docker run -d --name "$ws_app" \
    --read-only \
    -p 127.0.0.1:0:9090 \
    -e PORT=9090 \
    -e LOG_FORMAT=json \
    "$ws_image" > /dev/null
ws_port=$(docker port "$ws_app" 9090/tcp | head -n 1 | awk -F: '{ print $NF }')
ws_base="http://127.0.0.1:$ws_port"

wait_for_http "$ws_app" "$ws_base/readyz" workspace
check_running_nonroot "$ws_app" workspace
check_empty_probe "$ws_base" /livez
check_empty_probe "$ws_base" /readyz

scores_body=$(curl -fsS "$ws_base/scores")
if [ "$scores_body" != '{"exact":3,"winner":1}' ]; then
    echo "cloudrun-local.sh: FAIL: workspace GET /scores got '$scores_body'" >&2
    exit 1
fi
echo "ok   workspace: GET /scores"

pred_payload='{"matchId":"ned-fra","home":2,"away":1}'
pred_reply=$(curl -sS -w '\n%{http_code}' -X POST "$ws_base/predictions" -d "$pred_payload")
pred_code=$(printf '%s\n' "$pred_reply" | tail -n 1)
pred_body=$(printf '%s\n' "$pred_reply" | sed '$d')
if [ "$pred_code" != "201" ] || [ "$pred_body" != "$pred_payload" ]; then
    echo "cloudrun-local.sh: FAIL: workspace POST /predictions got $pred_code '$pred_body'" >&2
    exit 1
fi
echo "ok   workspace: POST /predictions (libs/contract codec)"

bad_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$ws_base/predictions" -d '{"matchId":"ned-fra"}')
if [ "$bad_code" != "400" ]; then
    echo "cloudrun-local.sh: FAIL: workspace invalid POST /predictions expected 400, got $bad_code" >&2
    exit 1
fi
echo "ok   workspace: invalid POST /predictions -> 400"

echo "=== 8. Verifying workspace build cache ignores sibling apps, unused libs, infra/ and tools/ ==="
printf '\n-- edited browser\n' >> "$ws_dir/apps/browser/src/Main.punk"
mkdir -p "$ws_dir/libs/unused/src"
printf '[package]\nsource-dir = "src"\nexposes = ["Unused"]\n' > "$ws_dir/libs/unused/punk.toml"
printf 'module Unused exposing (n)\n\nn : Int\nn =\n    1\n' > "$ws_dir/libs/unused/src/Unused.punk"
printf 'note\n' > "$ws_dir/infra/note.txt"
printf '#!/bin/sh\n' > "$ws_dir/tools/helper.sh"

DOCKER_BUILDKIT=1 docker build --progress=plain \
    --build-arg PUNK_ARCHIVE=punk-ci.tar.gz \
    -f "$ws_dir/apps/server/Dockerfile" \
    -t "$ws_image" "$ws_dir" > "$work/ws-rebuild.log" 2>&1

step_cached() {
    awk -v pat="$1" '
        index($0, pat) > 0 && $1 ~ /^#[0-9]+$/ { id = $1 }
        id != "" && $1 == id && $2 == "CACHED" { found = 1 }
        END { exit !found }
    ' "$2"
}
for step in 'COPY libs/contract ./libs/contract' 'COPY apps/server ./apps/server' 'cargo build --release --locked'; do
    if ! step_cached "$step" "$work/ws-rebuild.log"; then
        echo "cloudrun-local.sh: FAIL: workspace rebuild invalidated cached step '$step'" >&2
        cat "$work/ws-rebuild.log" >&2
        exit 1
    fi
done
echo "ok   workspace cache: editing apps/browser, libs/unused, infra/ and tools/ kept source and build layers CACHED"

echo "=== 9. Checking Cloud Logging JSON lines ==="
for container in "$pg_app" "$pg_app_unix" "$ws_app"; do
    if ! docker logs "$container" > "$work/logs.jsonl" 2> "$work/logs.stderr"; then
        echo "cloudrun-local.sh: FAIL: cannot read logs for $container" >&2
        cat "$work/logs.stderr" >&2
        exit 1
    fi
    python3 - "$work/logs.jsonl" <<'JSON'
import datetime, json, pathlib, sys
lines = pathlib.Path(sys.argv[1]).read_text().splitlines()
assert lines, "server wrote no startup logs"
for line in lines:
    assert "\x1b" not in line, "ANSI escape in redirected logs"
    entry = json.loads(line)
    assert entry["severity"] in {"DEBUG", "INFO", "WARNING", "ERROR"}, entry
    assert isinstance(entry["message"], str), entry
    datetime.datetime.fromisoformat(entry["time"].replace("Z", "+00:00"))
assert any("listens on" in json.loads(line)["message"] for line in lines)
JSON
    echo "ok   Cloud Logging: $container stdout is JSON with severity and time"
done
docker rm -f "$ws_app" > /dev/null

echo "cloudrun-local.sh: Cloud Run checks passed"
