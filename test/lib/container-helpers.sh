# Shared helpers for generated-container test scripts (`test/container.sh` and
# `test/cloudrun-local.sh`). Source with `. "$root/test/lib/container-helpers.sh"`.

# Pin Postgres and Mongo by multi-arch OCI index digest (same images as .github/workflows/punk.yml).
POSTGRES_IMAGE="postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a"
MONGO_IMAGE="mongo:7@sha256:9cd8fe3671ece58fce719a18daf16aab516a971f5f5ba59bed330ae10778c20f" # mongo:7 (7.0.50-jammy)

# Copies the repo's platform crates needed by an app into .punk/platforms/ and
# rewrites absolute repo paths in .punk/host/Cargo.toml to relative paths inside
# the Docker build context, without touching the generated Dockerfile.
# Pass a 5th argument `archive_dir` when the Docker build context is a parent
# workspace root rather than `app_dir`.
stage_platforms_in_context() {
    helper_root=$1
    app_dir=$2
    kind=$3
    helper_archive=$4
    archive_dir=${5:-$app_dir}
    dest="$app_dir/.punk/platforms"
    mkdir -p "$dest/server"
    # Optional dependencies are resolved even when their feature is off.
    # Keep the shared host/transport/telemetry path graph intact in the context.
    for crate in host http telemetry telemetry-runtime telemetry-tracing; do
        cp -R "$helper_root/platforms/server/$crate" "$dest/server/$crate"
    done
    case "$kind" in
        http)
            mkdir -p "$dest/server/hermit"
            cp -R "$helper_root/platforms/server/hermit/vendor" "$dest/server/hermit/vendor"
            ;;
        postgres)
            cp -R "$helper_root/platforms/server/postgres" "$dest/server/postgres"
            mkdir -p "$dest/server/hermit"
            cp -R "$helper_root/platforms/server/hermit/vendor" "$dest/server/hermit/vendor"
            ;;
        mongo)
            cp -R "$helper_root/platforms/server/mongo" "$dest/server/mongo"
            ;;
        *)
            echo "stage_platforms_in_context: unknown kind '$kind'" >&2
            exit 1
            ;;
    esac
    find "$dest" -type d -name target -prune -exec rm -rf {} +
    sed -i.bak "s|path = \"$helper_root/platforms/|path = \"../platforms/|g" "$app_dir/.punk/host/Cargo.toml"
    rm -f "$app_dir/.punk/host/Cargo.toml.bak"
    cp "$helper_archive" "$archive_dir/punk-ci.tar.gz"
    # Normalize the renamed scaffold's lock entry while keeping dependency
    # versions aligned with the archive, rather than resolving newer crates.
    cargo update --workspace --offline \
        --manifest-path "$app_dir/.punk/host/Cargo.toml"
}

# Verifies image size, non-root metadata, and absence of any shell binary.
check_image() {
    image=$1
    label=$2

    size_bytes=$(docker image inspect --format '{{.Size}}' "$image")
    size_mib=$(awk -v b="$size_bytes" 'BEGIN { printf "%.2f", b / 1048576 }')
    echo "image size ($label): ${size_mib} MiB (${size_bytes} bytes)"
    [ "$size_bytes" -gt 0 ] || { echo "FAIL ($label): image size is 0" >&2; exit 1; }

    img_user=$(docker image inspect --format '{{.Config.User}}' "$image")
    echo "image user ($label): ${img_user:-<empty>}"
    case "$img_user" in
        "" | 0 | 0:* | root | root:*)
            echo "FAIL ($label): image is configured to run as root (${img_user:-<empty>})" >&2
            exit 1 ;;
    esac

    # Scan every file path in the image filesystem for shell binaries.
    probe="punk-probe-${run_id:-$$}"
    docker create --name "$probe" "$image" > /dev/null
    shells=$(docker export "$probe" | tar -tf - | grep -E '(^|/)((ba|da|a|z|k)?sh|busybox)$' || true)
    docker rm -f "$probe" > /dev/null
    if [ -n "$shells" ]; then
        echo "FAIL ($label): image contains shell binaries:" >&2
        printf '%s\n' "$shells" >&2
        exit 1
    fi

    # Confirm invoking /bin/sh or /bin/bash cannot succeed.
    for sh_bin in /bin/sh /bin/bash; do
        if docker run --rm --entrypoint "$sh_bin" "$image" -c "echo shell" > /dev/null 2>&1; then
            echo "FAIL ($label): $sh_bin executed inside image" >&2
            exit 1
        fi
    done
    echo "ok   image ($label): non-root ($img_user), no shell, ${size_mib} MiB"
}

check_running_nonroot() {
    container=$1
    label=$2
    uids=$(docker top "$container" -o uid,user,pid,comm | awk 'NR > 1 { print $1 " " $2 }')
    if [ -z "$uids" ]; then
        echo "FAIL ($label): no running process found in $container" >&2
        exit 1
    fi
    if printf '%s\n' "$uids" | awk '$1 == "0" || $2 == "root" { found = 1 } END { exit !found }'; then
        echo "FAIL ($label): container process is running as root:" >&2
        docker top "$container" -o uid,user,pid,comm >&2
        exit 1
    fi
    echo "ok   runtime user ($label): non-root ($(printf '%s' "$uids" | tr '\n' ' '))"
}

wait_for_http() {
    container=$1
    url=$2
    label=$3
    for _ in $(seq 60); do
        if curl -fsS -m 2 "$url" > /dev/null 2>&1; then
            return 0
        fi
        running=$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || echo false)
        if [ "$running" != true ]; then
            echo "$label container exited early:" >&2
            docker logs "$container" >&2 || true
            exit 1
        fi
        sleep 1
    done
    echo "$label did not become healthy at $url:" >&2
    docker logs "$container" >&2 || true
    exit 1
}

run_http_smoke() {
    base=$1
    label=$2
    failures=0
    check() {
        if [ "$2" = "$3" ]; then
            echo "ok   $label: $1"
        else
            echo "FAIL $label: $1: expected '$2', got '$3'" >&2
            failures=$((failures + 1))
        fi
    }
    status() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }

    health=$(curl -fsS "$base/health")
    check "GET /health" '{"status":"ok"}' "$health"
    check "GET /items initially empty" '[]' "$(curl -fsS "$base/items")"

    created=$(curl -s -w '\n%{http_code}' -X POST "$base/items" -d '{"name":"first"}')
    create_code=$(printf '%s\n' "$created" | tail -n 1)
    create_body=$(printf '%s\n' "$created" | sed '$d')
    check "POST /items status" 201 "$create_code"
    id=$(printf '%s' "$create_body" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
    check "POST /items returns id" yes "$([ -n "$id" ] && echo yes || echo no)"

    show_body=$(curl -fsS "$base/items/$id")
    check "GET /items/<id> returns created item" 1 "$(printf '%s' "$show_body" | grep -c '"name":"first"' || true)"
    list_body=$(curl -fsS "$base/items")
    check "GET /items lists created item" 1 "$(printf '%s' "$list_body" | grep -c "\"$id\"" || true)"
    check "GET /unknown is 404" 404 "$(status "$base/unknown")"

    if [ "$failures" -gt 0 ]; then
        echo "$label had $failures HTTP smoke test failure(s)" >&2
        exit 1
    fi
}

# Verifies SIGTERM during an in-flight HTTP request drains cleanly (200 OK, exit 0, log line).
check_sigterm_drain() {
    container=$1
    port=$2
    label=$3
    python3 - "$port" "$container" "$label" <<'EOF'
import socket, subprocess, sys, time

port = int(sys.argv[1])
container = sys.argv[2]
label = sys.argv[3]

with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
    sock.settimeout(10)
    # Start a request so serve_with_shutdown holds an in-flight worker guard.
    sock.sendall(b"GET /health HTTP/1.1\r\nHost: localhost\r\n")
    time.sleep(0.3)
    subprocess.run(["docker", "kill", "--signal=TERM", container], check=True, stdout=subprocess.DEVNULL)
    time.sleep(0.5)
    # Finish the request while draining: server must answer 200 before exiting 0.
    sock.sendall(b"\r\n")
    chunks = []
    while True:
        data = sock.recv(4096)
        if not data:
            break
        chunks.append(data)
    reply = b"".join(chunks).decode("utf-8", errors="replace")
    if not reply.startswith("HTTP/1.1 200 OK\r\n"):
        sys.exit(f"FAIL ({label}): in-flight request during SIGTERM got:\n{reply}")

wait = subprocess.run(["docker", "wait", container], check=True, capture_output=True, text=True)
exit_code = wait.stdout.strip()
if exit_code != "0":
    logs = subprocess.run(["docker", "logs", container], capture_output=True, text=True)
    sys.exit(f"FAIL ({label}): container exited {exit_code} after SIGTERM, expected 0\n{logs.stdout}{logs.stderr}")

logs = subprocess.run(["docker", "logs", container], capture_output=True, text=True)
combined = logs.stdout + logs.stderr
if "received SIGTERM, shutting down gracefully" not in combined:
    sys.exit(f"FAIL ({label}): missing graceful SIGTERM log line\n{combined}")
print(f"ok   SIGTERM drain ({label}): in-flight request got 200 OK and container exited 0")
EOF
}
