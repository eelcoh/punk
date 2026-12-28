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
#   - host-owned `/livez` and `/readyz` probes (200, empty body)
#   - HTTP CRUD smoke check
#
# Pending follow-ups printed as skips (not yet enforced here):
#   - Cloud SQL Unix socket (`/cloudsql/<instance>/.s.PGSQL.5432`) under
#     Landlock ABI v9+ (#538, awaiting ambit `Grant` decision)
#   - graceful SIGTERM draining (#538, awaiting ambit-server-std shutdown API)
#   - Cloud Logging JSON lines with `severity` (#546, after #331)
#
# Run from the repo root after `zig build` and `sh test/setup.sh`. Needs docker,
# curl, and openssl.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
test -x "$punk" || { echo "cloudrun-local.sh: run 'zig build' first" >&2; exit 1; }
command -v docker > /dev/null 2>&1 || { echo "cloudrun-local.sh: docker is required" >&2; exit 1; }
command -v curl > /dev/null 2>&1 || { echo "cloudrun-local.sh: curl is required" >&2; exit 1; }
command -v openssl > /dev/null 2>&1 || { echo "cloudrun-local.sh: openssl is required" >&2; exit 1; }
git -C "$root" describe --tags --abbrev=0 > /dev/null 2>&1 || {
    echo "cloudrun-local.sh: git tag history is required (run 'git fetch --tags --unshallow' on shallow clones)" >&2
    exit 1
}

# Pin Postgres by multi-arch OCI index digest (same image as test/container.sh).
POSTGRES_IMAGE="postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a"

run_id="$$"
net="punk-cloudrun-$run_id"
pg_db="punk-cloudrun-db-$run_id"
pg_app="punk-cloudrun-app-$run_id"
pg_image="punk-ci-cloudrun:$run_id"
work=$(mktemp -d)
archive=""

cleanup() {
    docker rm -f "$pg_app" "$pg_db" > /dev/null 2>&1 || true
    docker network rm "$net" > /dev/null 2>&1 || true
    docker rmi -f "$pg_image" > /dev/null 2>&1 || true
    if [ -n "$archive" ]; then rm -f "$archive"; fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

echo "=== Packing punk archive for Cloud Run container build ==="
archive_rel=$(sh "$root/tools/release/package.sh" "v0.0.0-cloudrun-$run_id")
archive="$root/$archive_rel"
test -f "$archive" || { echo "cloudrun-local.sh: package.sh did not produce $archive" >&2; exit 1; }

docker network create "$net" > /dev/null

# Stage the repo's platform crates into .punk/platforms/ and rewrite absolute
# paths in .punk/host/Cargo.toml without modifying the generated Dockerfile.
stage_platforms_in_context() {
    app_dir=$1
    dest="$app_dir/.punk/platforms"
    mkdir -p "$dest/server/hermit"
    cp -R "$root/platforms/server/host" "$dest/server/host"
    cp -R "$root/platforms/server/postgres" "$dest/server/postgres"
    cp -R "$root/platforms/server/hermit/vendor" "$dest/server/hermit/vendor"
    find "$dest" -type d -name target -prune -exec rm -rf {} +
    sed -i.bak "s|path = \"$root/platforms/|path = \"../platforms/|g" "$app_dir/.punk/host/Cargo.toml"
    rm -f "$app_dir/.punk/host/Cargo.toml.bak"
    cp "$archive" "$app_dir/punk-ci.tar.gz"
    cargo generate-lockfile --manifest-path "$app_dir/.punk/host/Cargo.toml"
}

check_image() {
    image=$1
    img_user=$(docker image inspect --format '{{.Config.User}}' "$image")
    case "$img_user" in
        "" | 0 | 0:* | root | root:*)
            echo "cloudrun-local.sh: FAIL: image runs as root (${img_user:-<empty>})" >&2
            exit 1 ;;
    esac

    probe="punk-cloudrun-probe-$run_id"
    docker create --name "$probe" "$image" > /dev/null
    shells=$(docker export "$probe" | tar -tf - | grep -E '(^|/)((ba|da|a|z|k)?sh|busybox)$' || true)
    docker rm -f "$probe" > /dev/null
    if [ -n "$shells" ]; then
        echo "cloudrun-local.sh: FAIL: image contains shell binaries:" >&2
        printf '%s\n' "$shells" >&2
        exit 1
    fi
    echo "ok   image: non-root ($img_user), no shell"
}

check_running_nonroot() {
    container=$1
    uids=$(docker top "$container" -o uid,user,pid,comm | awk 'NR > 1 { print $1 " " $2 }')
    if [ -z "$uids" ]; then
        echo "cloudrun-local.sh: FAIL: no running process found in $container" >&2
        exit 1
    fi
    if printf '%s\n' "$uids" | awk '$1 == "0" || $2 == "root" { found = 1 } END { exit !found }'; then
        echo "cloudrun-local.sh: FAIL: container process is running as root" >&2
        docker top "$container" -o uid,user,pid,comm >&2
        exit 1
    fi
    echo "ok   runtime user: non-root ($(printf '%s' "$uids" | tr '\n' ' '))"
}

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
stage_platforms_in_context "$app_dir"
docker build --build-arg PUNK_ARCHIVE=punk-ci.tar.gz -t "$pg_image" "$app_dir"
check_image "$pg_image"

echo "=== 2. Starting Postgres 16 with required TLS (verify-full) ==="
docker run -d --name "$pg_db" --network "$net" \
    -e POSTGRES_USER=smoke_owner \
    -e POSTGRES_PASSWORD=owner-secret \
    -e POSTGRES_DB=smoke \
    "$POSTGRES_IMAGE" > /dev/null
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
    -e DATABASE_CA \
    -e "DATABASE_OWNER_URL=postgres://smoke_owner:owner-secret@$pg_db/smoke?sslmode=verify-full" \
    -e "DATABASE_URL=postgres://smoke_app:app-secret@$pg_db/smoke?sslmode=verify-full" \
    "$pg_image" > /dev/null
unset DATABASE_CA

host_port=$(docker port "$pg_app" 9090/tcp | head -n 1 | awk -F: '{ print $NF }')
base="http://127.0.0.1:$host_port"

ready=no
for _ in $(seq 60); do
    if curl -fsS -m 2 "$base/readyz" > /dev/null 2>&1; then
        ready=yes
        break
    fi
    if [ "$(docker inspect --format '{{.State.Running}}' "$pg_app" 2>/dev/null || echo false)" != true ]; then
        echo "cloudrun-local.sh: container exited early:" >&2
        docker logs "$pg_app" >&2 || true
        exit 1
    fi
    sleep 1
done
[ "$ready" = yes ] || { echo "cloudrun-local.sh: /readyz did not become 200" >&2; docker logs "$pg_app" >&2 || true; exit 1; }

check_running_nonroot "$pg_app"
check_empty_probe "$base" /livez
check_empty_probe "$base" /readyz

echo "=== 4. Running HTTP CRUD checks over PORT=9090 + TLS ==="
test "$(curl -fsS "$base/health")" = '{"status":"ok"}'
test "$(curl -fsS "$base/items")" = '[]'
created=$(curl -sS -w '\n%{http_code}' -X POST "$base/items" -d '{"name":"cloudrun"}')
test "$(printf '%s\n' "$created" | tail -n 1)" = 201
id=$(printf '%s\n' "$created" | sed '$d' | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
test -n "$id"
curl -fsS "$base/items/$id" | grep -q '"name":"cloudrun"'
test "$(curl -sS -o /dev/null -w '%{http_code}' "$base/unknown")" = 404
echo "ok   HTTP CRUD over PORT=9090 and Postgres TLS (verify-full)"

echo "=== 5. Checking pending Cloud Run contract items ==="
echo "skip Cloud SQL Unix socket under Landlock ABI v9+: awaiting ambit Grant decision (#538)"
echo "skip graceful SIGTERM drain: awaiting ambit-server-std shutdown API (#538)"
echo "skip Cloud Logging JSON lines with severity: tracked in #546 (after #331)"

echo "cloudrun-local.sh: Cloud Run checks for current capabilities passed"
