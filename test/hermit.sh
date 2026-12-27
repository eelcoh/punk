#!/bin/sh
# The notes API of the tutorial (examples/tutorial/notes) as a Hermit
# unikernel: builds it with its unikernel.sh, boots it in QEMU against the
# Postgres of PUNK_TEST_POSTGRES (as its superuser, which owns the tables),
# and exercises both plaintext and TLS-by-DNS-name connections over HTTP.
#
# TLS tests generate throwaway CA and server certificates with openssl and run
# a local UDP DNS responder (resolving pg.test -> 10.0.2.2) plus a Postgres
# SSLRequest TLS proxy inside an unprivileged Linux user+mount+network
# namespace, with no external network dependency:
#   1. Positive: pg.test signed by throwaway CA + DATABASE_CA + sslmode=verify-full
#   2. Negative 1: same server, no DATABASE_CA (bundled webpki-roots rejects untrusted CA)
#   3. Negative 2: cert for other.test, DATABASE_CA set (hostname mismatch rejected)
#   4. Client certificate (#195): a proxy that requires a client certificate signed
#      by the CA; DATABASE_CLIENT_CERT and DATABASE_CLIENT_KEY come through the
#      secret channel, and a certificate without its key fails at startup
#
# Run from the repo root after `zig build`; needs psql, QEMU, openssl, python3,
# unshare and rustup.
set -eu
# The CI step that runs this script stops it after 10 minutes. Every long
# wait below ends by this deadline, so a hang still prints its log tail.
deadline=$(( $(date +%s) + ${HERMIT_DEADLINE_SECONDS:-540} ))
before_deadline() { [ "$(date +%s)" -lt "$deadline" ]; }

root=$(pwd)
punk="$root/zig-out/bin/punk"
: "${PUNK_TEST_POSTGRES:?set PUNK_TEST_POSTGRES to a Postgres superuser URL on this computer}"
# Parse host and port from PUNK_TEST_POSTGRES for both the plaintext VM and TLS proxy.
pg_host=$(python3 - "$PUNK_TEST_POSTGRES" <<'PY'
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
print(u.hostname or "127.0.0.1")
PY
)
pg_port=$(python3 - "$PUNK_TEST_POSTGRES" <<'PY'
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
print(u.port or 5432)
PY
)
app_pw="app-secret"
owner_pw="owner-secret-7b31"
api_key="hermit-key"
owner_auth="notes_hermit_owner:$owner_pw"
port=${HERMIT_HTTP_PORT:-8089}
tls_port=${HERMIT_TLS_PORT:-8090}
work=$(mktemp -d)
log="$work/plain.log"
pid=""
relay_pid=""

cleanup() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
    if [ -n "$relay_pid" ]; then kill "$relay_pid" 2>/dev/null || true; fi
    pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
    pkill -f "hostfwd=tcp::$tls_port-" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

psql -q "$PUNK_TEST_POSTGRES" -c "DO \$\$ BEGIN CREATE ROLE notes_hermit_app LOGIN PASSWORD '$app_pw';
    EXCEPTION WHEN duplicate_object THEN ALTER ROLE notes_hermit_app LOGIN PASSWORD '$app_pw'; END \$\$"
psql -q "$PUNK_TEST_POSTGRES" -c "DO \$\$ BEGIN CREATE ROLE notes_hermit_owner LOGIN PASSWORD '$owner_pw';
    EXCEPTION WHEN duplicate_object THEN ALTER ROLE notes_hermit_owner LOGIN PASSWORD '$owner_pw'; END \$\$"
PGOPTIONS=--client-min-messages=warning psql -q "$PUNK_TEST_POSTGRES" \
    -c "DROP DATABASE IF EXISTS notes_hermit" \
    -c "CREATE DATABASE notes_hermit OWNER notes_hermit_owner" \
    -c "DROP DATABASE IF EXISTS notes_hermit_tls" \
    -c "CREATE DATABASE notes_hermit_tls OWNER notes_hermit_owner"
for db in notes_hermit notes_hermit_tls; do
    db_url="${PUNK_TEST_POSTGRES%/*}/$db"
    psql -q "$db_url" -c "ALTER SCHEMA public OWNER TO notes_hermit_owner"
done

assert_no_secrets_leaked() {
    logfile=$1
    for secret in "$app_pw" "$owner_pw" "$api_key" "bootargs =" "boot_info ="; do
        if grep -Fq "$secret" "$logfile"; then
            echo "hermit: FAIL: secret or bootarg line ($secret) leaked into $logfile" >&2
            exit 1
        fi
    done
    echo "ok   [no-secret-leak] $(basename "$logfile") contains no passwords, API key, bootargs, or boot_info"
}

assert_qemu_cmdline_clean() {
    target_port=$1
    shift
    python3 - "$target_port" "$@" <<'PY'
import os
import pathlib
import sys

target_port = sys.argv[1]
forbidden = sys.argv[2:]
matched = []
for p in pathlib.Path("/proc").iterdir():
    if not p.name.isdigit():
        continue
    try:
        raw = (p / "cmdline").read_bytes()
    except OSError:
        continue
    if not raw:
        continue
    args = [a.decode("utf-8", errors="replace") for a in raw.split(b"\x00") if a]
    if not args or os.path.basename(args[0]) != "qemu-system-x86_64":
        continue
    joined = " ".join(args)
    if f"hostfwd=tcp::{target_port}-" not in joined:
        continue
    matched.append(joined)

assert matched, f"no live qemu-system-x86_64 process found for port {target_port}"
for cmdline in matched:
    assert "env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" in cmdline, (
        f"missing PUNK_SECRETS_URL in QEMU cmdline: {cmdline}"
    )
    for needle in forbidden:
        assert needle not in cmdline, f"secret needle {needle!r} leaked into /proc/<pid>/cmdline"

print(f"ok   [qemu-cmdline] port {target_port}: PUNK_SECRETS_URL set, 0 secret needles in /proc/<pid>/cmdline")
PY
}

# What Postgres sees when a guest stops answering (#411): every other
# session with its state and statement, and every lock that is waited for.
# A statement that is `active` or waits for a lock points at the database;
# an `idle` owner session points at the guest or its network.
postgres_state() {
    echo "--- postgres sessions (other than this one)"
    psql -X -q -A -F ' | ' "$PUNK_TEST_POSTGRES" -c "SELECT pid, usename, datname, state, wait_event_type, wait_event,
            now() - state_change AS for, left(regexp_replace(query, '\s+', ' ', 'g'), 160) AS query
        FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND backend_type = 'client backend'" 2>&1 || true
    echo "--- postgres locks waited for"
    psql -X -q -A -F ' | ' "$PUNK_TEST_POSTGRES" -c "SELECT l.pid, l.locktype, l.mode, l.relation::regclass, pg_blocking_pids(l.pid) AS blocked_by
        FROM pg_locks l WHERE NOT l.granted" 2>&1 || true
}

# Says what a wait for the guest gave up on, with the guest log and
# Postgres's view, so a hang names its place (#411).
gave_up() { # message, url, started, log
    echo "hermit: $1"
    echo "  waited $(( $(date +%s) - $3 ))s for GET $2 to answer (1 s per try)"
    echo "  last guest line: $(grep -v '^ *$' "$4" | tail -n 1)"
    postgres_state
    echo "--- log"; tail -n 80 "$4"
}

run_notes_http_checks() {
    base=$1
    label=$2
    failures=0
    check() { # name, expected, actual
        if [ "$2" = "$3" ]; then echo "ok   [$label] $1"; else echo "FAIL [$label] $1: expected '$2', got '$3'"; failures=$((failures + 1)); fi
    }
    status() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }

    key="Authorization: Bearer $api_key"
    check "the tables are made" 200 "$(status "$base/notes")"
    check "writing needs the key" 401 "$(status -X POST "$base/notes" -d '{"title": "Milk", "body": "2 litres"}')"
    created=$(curl -s -X POST -H "$key" "$base/notes" -d '{"title": "Milk", "body": "2 litres"}' || true)
    id=$(printf '%s' "$created" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
    check "a new note has an id" yes "$([ -n "$id" ] && echo yes || echo no)"
    check "it can be read back" 200 "$(status "$base/notes/$id")"
    check "it is in the list" 1 "$( (curl -s "$base/notes" || true) | grep -o "\"$id\"" | wc -l | tr -d ' ')"
    check "a bad body" 400 "$(status -X POST -H "$key" "$base/notes" -d '{"title": "Milk"}')"
    check "it can be deleted" 204 "$(status -X DELETE -H "$key" "$base/notes/$id")"
    check "then it is gone" 404 "$(status "$base/notes/$id")"

    return "$failures"
}

cd examples/tutorial/notes/.punk/host
hermit_target_dir="$PWD/target"
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) hermit_target_dir="$CARGO_TARGET_DIR" ;;
        *) hermit_target_dir="$PWD/$CARGO_TARGET_DIR" ;;
    esac
fi

echo "=== 1. Plaintext Hermit unikernel smoke test (10.0.2.2, sslmode=disable) ==="
(
    unset DATABASE_CA
    PUNK="$punk" PORT=$port API_KEY="$api_key" \
        DATABASE_URL="postgres://notes_hermit_app:$app_pw@10.0.2.2:$pg_port/notes_hermit?sslmode=disable" \
        DATABASE_OWNER_URL="postgres://$owner_auth@10.0.2.2:$pg_port/notes_hermit?sslmode=disable" \
        exec sh unikernel.sh
) > "$log" 2>&1 &
pid=$!

base="http://localhost:$port"
# The first build (the kernel too) takes minutes; then QEMU boots in seconds.
up=no
started=$(date +%s)
while before_deadline; do
    curl -fs -o /dev/null -m 1 "$base/readyz" && { up=yes; break; }
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
if [ "$up" = no ]; then
    gave_up "the notes API did not come up" "$base/notes" "$started" "$log"; exit 1
fi

assert_qemu_cmdline_clean "$port" "$app_pw" "$owner_pw" "$api_key" "DATABASE_URL=" "DATABASE_OWNER_URL=" "API_KEY="

if ! run_notes_http_checks "$base" plain; then
    echo "hermit: plaintext checks failed"; echo "--- log"; tail -n 60 "$log"; exit 1
fi
kill "$pid" 2>/dev/null || true
pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=""
assert_no_secrets_leaked "$log"

cp "$hermit_target_dir/x86_64-unknown-hermit/release/notes" "$work/notes-no-ca"

echo "=== 2. Generating throwaway RSA-2048 CA and server certificates (pg.test & other.test) ==="
openssl genrsa -out "$work/ca.key" 2048 2>/dev/null
openssl req -x509 -new -key "$work/ca.key" -sha256 -days 2 \
    -subj "/CN=punk-hermit-test-ca" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$work/ca.pem"

make_server_cert() {
    name=$1
    prefix=$2
    openssl ecparam -name prime256v1 -genkey -noout -out "$work/$prefix.key"
    openssl req -new -key "$work/$prefix.key" -subj "/CN=$name" -out "$work/$prefix.csr"
    printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$name" > "$work/$prefix.ext"
    openssl x509 -req -in "$work/$prefix.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" \
        -CAcreateserial -sha256 -days 2 -extfile "$work/$prefix.ext" -out "$work/$prefix.pem" 2>/dev/null
}
make_server_cert pg.test pg-test
make_server_cert other.test other-test

# A client certificate for mutual TLS (#195), signed by the same CA.
openssl ecparam -name prime256v1 -genkey -noout -out "$work/client.key"
openssl req -new -key "$work/client.key" -subj "/CN=notes_hermit_app" -out "$work/client.csr"
printf 'extendedKeyUsage=clientAuth\n' > "$work/client.ext"
openssl x509 -req -in "$work/client.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" \
    -CAcreateserial -sha256 -days 2 -extfile "$work/client.ext" -out "$work/client.pem" 2>/dev/null
client_cert_b64=$(base64 < "$work/client.pem" | tr -d ' \t\r\n')
client_key_b64=$(base64 < "$work/client.key" | tr -d ' \t\r\n')
# A line of the key's PEM body, to look for in logs and command lines.
client_key_line=$(sed -n 2p "$work/client.key")

ca_b64=$(base64 < "$work/ca.pem" | tr -d ' \t\r\n')
printf 'nameserver 127.0.0.55\n' > "$work/resolv.conf"

echo "=== 2b. Building Hermit image with embedded DATABASE_CA ==="
PUNK="$punk" DATABASE_CA="$ca_b64" CARGO_TARGET_DIR="$hermit_target_dir" \
    HERMIT_LOG_LEVEL_FILTER=Warn \
    cargo build --release --target x86_64-unknown-hermit
cp "$hermit_target_dir/x86_64-unknown-hermit/release/notes" "$work/notes-with-ca"

# Host-side Unix-socket-to-Postgres relay so the isolated DNS/TLS netns can reach PUNK_TEST_POSTGRES.
cat > "$work/host_relay.py" <<'PY'
import os, socket, sys, threading

sock_path, target_host, target_port = sys.argv[1], sys.argv[2], int(sys.argv[3])
if os.path.exists(sock_path):
    os.unlink(sock_path)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(64)

def pipe(src, dst):
    try:
        while True:
            data = src.recv(16384)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

def handle(client):
    try:
        upstream = socket.create_connection((target_host, target_port), timeout=5)
        upstream.settimeout(None)
    except OSError:
        client.close()
        return
    t1 = threading.Thread(target=pipe, args=(client, upstream), daemon=True)
    t2 = threading.Thread(target=pipe, args=(upstream, client), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    client.close()
    upstream.close()

while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PY
python3 "$work/host_relay.py" "$work/pg.sock" "$pg_host" "$pg_port" &
relay_pid=$!
for _ in $(seq 30); do
    [ -S "$work/pg.sock" ] && break
    sleep 0.1
done
test -S "$work/pg.sock"

# Local UDP DNS responder (pg.test -> 10.0.2.2) + Postgres SSLRequest TLS proxy
# running inside the isolated network namespace.
cat > "$work/net_services.py" <<'PY'
import socket, ssl, struct, sys, threading

sock_path = sys.argv[1]
ok_cert, ok_key = sys.argv[2], sys.argv[3]
bad_cert, bad_key = sys.argv[4], sys.argv[5]
dns_log = sys.argv[6]
proxy_log = sys.argv[7]
client_ca = sys.argv[8]

SSL_REQUEST = b"\x00\x00\x00\x08\x04\xd2\x16\x2f"

def log_line(path, msg):
    with open(path, "a", encoding="utf-8") as f:
        f.write(msg + "\n")

def parse_qname(pkt, offset):
    labels = []
    while offset < len(pkt):
        ln = pkt[offset]
        offset += 1
        if ln == 0:
            break
        labels.append(pkt[offset:offset + ln].decode("ascii", errors="replace"))
        offset += ln
    return ".".join(labels), offset

def build_dns_response(pkt):
    txid, flags, qdcount = struct.unpack("!HHH", pkt[:6])
    name, end = parse_qname(pkt, 12)
    qtype, qclass = struct.unpack("!HH", pkt[end:end + 4])
    question = pkt[12:end + 4]
    rd = flags & 0x0100
    if name.lower().rstrip(".") == "pg.test":
        if qtype == 1:  # A
            log_line(dns_log, f"dns: A {name} -> 10.0.2.2")
            hdr = struct.pack("!HHHHHH", txid, 0x8180 | rd, 1, 1, 0, 0)
            ans = struct.pack("!HHHIH4s", 0xC00C, 1, 1, 60, 4, socket.inet_aton("10.0.2.2"))
            return hdr + question + ans
        # NODATA for AAAA / other qtypes so Hermit does not wait for timeout.
        log_line(dns_log, f"dns: qtype={qtype} {name} -> NODATA")
        hdr = struct.pack("!HHHHHH", txid, 0x8180 | rd, 1, 0, 0, 0)
        return hdr + question
    log_line(dns_log, f"dns: {name} -> NXDOMAIN")
    hdr = struct.pack("!HHHHHH", txid, 0x8183 | rd, 1, 0, 0, 0)
    return hdr + question

def run_dns():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.55", 53))
    log_line(dns_log, "dns: listening on 127.0.0.55:53")
    while True:
        pkt, addr = s.recvfrom(4096)
        if len(pkt) < 12:
            continue
        try:
            resp = build_dns_response(pkt)
            s.sendto(resp, addr)
        except Exception as e:
            log_line(dns_log, f"dns: error {e}")

def pipe(src, dst):
    try:
        while True:
            data = src.recv(16384)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

def handle_pg_tls(client, ctx, label):
    try:
        client.settimeout(10)
        req = b""
        while len(req) < 8:
            chunk = client.recv(8 - len(req))
            if not chunk:
                return
            req += chunk
        if req != SSL_REQUEST:
            log_line(proxy_log, f"proxy[{label}]: expected SSLRequest, got {req!r}")
            return
        client.sendall(b"S")
        tls_conn = ctx.wrap_socket(client, server_side=True)
        tls_conn.settimeout(None)
        log_line(proxy_log, f"proxy[{label}]: TLS handshake ok ({tls_conn.version()})")
        peer = tls_conn.getpeercert()
        if peer:
            subject = dict(item for rdn in peer["subject"] for item in rdn)
            log_line(proxy_log, f"proxy[{label}]: client certificate verified (CN={subject.get('commonName')})")
        upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        upstream.connect(sock_path)
        t1 = threading.Thread(target=pipe, args=(tls_conn, upstream), daemon=True)
        t2 = threading.Thread(target=pipe, args=(upstream, tls_conn), daemon=True)
        t1.start()
        t2.start()
        t1.join()
        t2.join()
        upstream.close()
        tls_conn.close()
    except ssl.SSLError as e:
        log_line(proxy_log, f"proxy[{label}]: TLS handshake rejected ({e})")
    except OSError as e:
        log_line(proxy_log, f"proxy[{label}]: io error ({e})")
    finally:
        try:
            client.close()
        except OSError:
            pass

def run_tls_proxy(port, cert, key, label, require_client_cert=False):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert, keyfile=key)
    if require_client_cert:
        # Like Postgres' clientcert=verify-ca: no certificate signed by the CA, no connection.
        ctx.verify_mode = ssl.CERT_REQUIRED
        ctx.load_verify_locations(cafile=client_ca)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(64)
    log_line(proxy_log, f"proxy[{label}]: listening on 127.0.0.1:{port}")
    while True:
        c, _ = srv.accept()
        threading.Thread(target=handle_pg_tls, args=(c, ctx, label), daemon=True).start()

threading.Thread(target=run_dns, daemon=True).start()
threading.Thread(target=run_tls_proxy, args=(15432, ok_cert, ok_key, "pg.test"), daemon=True).start()
threading.Thread(target=run_tls_proxy, args=(15433, bad_cert, bad_key, "other.test"), daemon=True).start()
threading.Thread(target=run_tls_proxy, args=(15434, ok_cert, ok_key, "mtls", True), daemon=True).start()

threading.Event().wait()
PY

# Run all 3 Hermit TLS + DNS tests inside an isolated user+mount+network namespace
# with our local DNS responder bound to 127.0.0.55:53 and private /etc/resolv.conf.
cat > "$work/run_tls_tests.sh" <<'EOF'
#!/bin/sh
set -eu

ip link set lo up
mount --bind "$WORK/resolv.conf" /etc/resolv.conf

python3 "$WORK/net_services.py" \
    "$WORK/pg.sock" \
    "$WORK/pg-test.pem" "$WORK/pg-test.key" \
    "$WORK/other-test.pem" "$WORK/other-test.key" \
    "$WORK/dns.log" "$WORK/proxy.log" "$WORK/ca.pem" &
svc_pid=$!
vm_pid=""
cleanup_ns() {
    if [ -n "$vm_pid" ]; then kill "$vm_pid" 2>/dev/null || true; fi
    kill "$svc_pid" 2>/dev/null || true
    pkill -f "hostfwd=tcp::$TLS_PORT-" 2>/dev/null || true
}
trap cleanup_ns EXIT INT TERM

for _ in $(seq 50); do
    grep -q 'listening on 127.0.0.55:53' "$WORK/dns.log" 2>/dev/null && \
        grep -q 'listening on 127.0.0.1:15434' "$WORK/proxy.log" 2>/dev/null && break
    sleep 0.1
done
grep -q 'listening on 127.0.0.55:53' "$WORK/dns.log"
grep -q 'listening on 127.0.0.1:15434' "$WORK/proxy.log"

assert_no_ca_leaked() {
    logfile=$1
    if grep -q 'BEGIN CERTIFICATE' "$logfile" || grep -Fq "$CA_B64" "$logfile"; then
        echo "hermit: FAIL: certificate contents leaked into $logfile" >&2
        exit 1
    fi
}

assert_no_secrets_leaked() {
    logfile=$1
    for secret in "$APP_PW" "$OWNER_PW" "$API_KEY" "$CLIENT_KEY_B64" "$CLIENT_KEY_LINE" "PRIVATE KEY" "bootargs =" "boot_info ="; do
        if grep -Fq "$secret" "$logfile"; then
            echo "hermit: FAIL: secret or bootarg line ($secret) leaked into $logfile" >&2
            exit 1
        fi
    done
    echo "ok   [no-secret-leak] $(basename "$logfile") contains no passwords, API key, bootargs, or boot_info"
}

assert_ns_cmdline_clean() {
    target_port=$1
    shift
    python3 - "$target_port" "$@" <<'PY'
import os
import pathlib
import sys

target_port = sys.argv[1]
forbidden = sys.argv[2:]
matched = []
for p in pathlib.Path("/proc").iterdir():
    if not p.name.isdigit():
        continue
    try:
        raw = (p / "cmdline").read_bytes()
    except OSError:
        continue
    if not raw:
        continue
    args = [a.decode("utf-8", errors="replace") for a in raw.split(b"\x00") if a]
    if not args or os.path.basename(args[0]) != "qemu-system-x86_64":
        continue
    joined = " ".join(args)
    if f"hostfwd=tcp::{target_port}-" not in joined:
        continue
    matched.append(joined)

assert matched, f"no live qemu-system-x86_64 process found for port {target_port}"
for cmdline in matched:
    assert "env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" in cmdline, (
        f"missing PUNK_SECRETS_URL in QEMU cmdline: {cmdline}"
    )
    for needle in forbidden:
        assert needle not in cmdline, f"secret needle {needle!r} leaked into /proc/<pid>/cmdline"

print(f"ok   [qemu-cmdline] port {target_port}: PUNK_SECRETS_URL set, 0 secret needles in /proc/<pid>/cmdline")
PY
}

echo "=== 3. Positive TLS + DNS test (pg.test, embedded RSA-2048 CA, sslmode=verify-full) ==="
HERMIT_SKIP_BUILD=1 HERMIT_BINARY="$WORK/notes-with-ca" PUNK="$PUNK" PORT="$TLS_PORT" API_KEY="$API_KEY" \
    DATABASE_URL="postgres://notes_hermit_app:$APP_PW@pg.test:15432/notes_hermit_tls?sslmode=verify-full" \
    DATABASE_OWNER_URL="postgres://$OWNER_AUTH@pg.test:15432/notes_hermit_tls?sslmode=verify-full" \
    sh unikernel.sh > "$WORK/tls-ok.log" 2>&1 &
vm_pid=$!

base="http://127.0.0.1:$TLS_PORT"
up=no
started=$(date +%s)
for _ in $(seq 90); do
    curl -fs -o /dev/null -m 1 "$base/readyz" && { up=yes; break; }
    kill -0 "$vm_pid" 2>/dev/null || break
    sleep 1
done
if [ "$up" = no ]; then
    echo "hermit: TLS positive test did not come up" >&2
    echo "  waited $(( $(date +%s) - started ))s for GET $base/notes to answer (1 s per try)" >&2
    echo "--- dns.log ---"; cat "$WORK/dns.log" >&2 || true
    echo "--- proxy.log ---"; cat "$WORK/proxy.log" >&2 || true
    echo "--- vm log ---"; tail -n 80 "$WORK/tls-ok.log" >&2 || true
    exit 1
fi

assert_ns_cmdline_clean "$TLS_PORT" "$APP_PW" "$OWNER_PW" "$API_KEY" "DATABASE_URL=" "DATABASE_OWNER_URL=" "API_KEY="

failures=0
check() {
    if [ "$2" = "$3" ]; then echo "ok   [tls-positive] $1"; else echo "FAIL [tls-positive] $1: expected '$2', got '$3'" >&2; failures=$((failures + 1)); fi
}
status() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }
key="Authorization: Bearer $API_KEY"
check "the tables are made over TLS" 200 "$(status "$base/notes")"
check "writing needs the key" 401 "$(status -X POST "$base/notes" -d '{"title": "TLS", "body": "ok"}')"
created=$(curl -s -X POST -H "$key" "$base/notes" -d '{"title": "TLS", "body": "verified"}' || true)
id=$(printf '%s' "$created" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
check "a new note has an id" yes "$([ -n "$id" ] && echo yes || echo no)"
check "it can be read back" 200 "$(status "$base/notes/$id")"
check "it is in the list" 1 "$( (curl -s "$base/notes" || true) | grep -o "\"$id\"" | wc -l | tr -d ' ')"
check "it can be deleted" 204 "$(status -X DELETE -H "$key" "$base/notes/$id")"
check "then it is gone" 404 "$(status "$base/notes/$id")"
check "DNS resolved pg.test" yes "$(grep -q 'dns: A pg.test -> 10.0.2.2' "$WORK/dns.log" && echo yes || echo no)"
check "TLS handshake completed" yes "$(grep -q 'proxy\[pg\.test\]: TLS handshake ok' "$WORK/proxy.log" && echo yes || echo no)"

kill "$vm_pid" 2>/dev/null || true
pkill -f "hostfwd=tcp::$TLS_PORT-" 2>/dev/null || true
wait "$vm_pid" 2>/dev/null || true
vm_pid=""
assert_no_ca_leaked "$WORK/tls-ok.log"
assert_no_secrets_leaked "$WORK/tls-ok.log"
if [ "$failures" -gt 0 ]; then
    echo "hermit: TLS positive test had $failures failure(s)" >&2
    tail -n 60 "$WORK/tls-ok.log" >&2 || true
    exit 1
fi

run_negative_tls_test() {
    label=$1
    expected_re=$2
    logfile=$3
    binary=$4
    target_port=$5

    HERMIT_SKIP_BUILD=1 HERMIT_BINARY="$binary" PUNK="$PUNK" PORT="$TLS_PORT" API_KEY="$API_KEY" \
        DATABASE_URL="postgres://notes_hermit_app:$APP_PW@pg.test:$target_port/notes_hermit_tls?sslmode=verify-full" \
        DATABASE_OWNER_URL="postgres://$OWNER_AUTH@pg.test:$target_port/notes_hermit_tls?sslmode=verify-full" \
        sh unikernel.sh > "$logfile" 2>&1 &
    vm_pid=$!

    exited=no
    for _ in $(seq 60); do
        if ! kill -0 "$vm_pid" 2>/dev/null; then
            exited=yes
            break
        fi
        sleep 1
    done
    if [ "$exited" = no ]; then
        kill "$vm_pid" 2>/dev/null || true
        pkill -f "hostfwd=tcp::$TLS_PORT-" 2>/dev/null || true
        wait "$vm_pid" 2>/dev/null || true
        vm_pid=""
        echo "FAIL [$label] unikernel hung instead of failing at startup" >&2
        tail -n 80 "$logfile" >&2 || true
        exit 1
    fi
    rc=0
    wait "$vm_pid" || rc=$?
    vm_pid=""
    assert_no_ca_leaked "$logfile"
    assert_no_secrets_leaked "$logfile"
    if [ "$rc" -eq 0 ]; then
        echo "FAIL [$label] unikernel exited 0 unexpectedly" >&2
        tail -n 60 "$logfile" >&2 || true
        exit 1
    fi
    if ! grep -Eq "$expected_re" "$logfile"; then
        echo "FAIL [$label] expected error matching /$expected_re/" >&2
        tail -n 80 "$logfile" >&2 || true
        exit 1
    fi
    echo "ok   [$label] failed fast at startup with expected TLS error"
}

echo "=== 4. Negative TLS test 1: bundled webpki-roots rejects untrusted CA ==="
run_negative_tls_test \
    "tls-untrusted-ca" \
    "UnknownIssuer|invalid peer certificate" \
    "$WORK/tls-untrusted.log" \
    "$WORK/notes-no-ca" \
    15432

echo "=== 5. Negative TLS test 2: embedded DATABASE_CA rejects certificate for wrong hostname ==="
run_negative_tls_test \
    "tls-wrong-hostname" \
    "NotValidForName|not valid for name" \
    "$WORK/tls-wrong-host.log" \
    "$WORK/notes-with-ca" \
    15433

echo "=== 5b. Client certificate (#195): DATABASE_CLIENT_CERT and DATABASE_CLIENT_KEY through the secret channel ==="
export DATABASE_CLIENT_CERT="$CLIENT_CERT_B64" DATABASE_CLIENT_KEY="$CLIENT_KEY_B64"
HERMIT_SKIP_BUILD=1 HERMIT_BINARY="$WORK/notes-with-ca" PUNK="$PUNK" PORT="$TLS_PORT" API_KEY="$API_KEY" \
    DATABASE_URL="postgres://notes_hermit_app:$APP_PW@pg.test:15434/notes_hermit_tls?sslmode=verify-full" \
    DATABASE_OWNER_URL="postgres://$OWNER_AUTH@pg.test:15434/notes_hermit_tls?sslmode=verify-full" \
    sh unikernel.sh > "$WORK/mtls-ok.log" 2>&1 &
vm_pid=$!
unset DATABASE_CLIENT_CERT DATABASE_CLIENT_KEY
up=no
for _ in $(seq 90); do
    curl -fs -o /dev/null -m 1 "$base/readyz" && { up=yes; break; }
    kill -0 "$vm_pid" 2>/dev/null || break
    sleep 1
done
if [ "$up" = no ]; then
    echo "hermit: client certificate test did not come up" >&2
    echo "--- proxy.log ---"; cat "$WORK/proxy.log" >&2 || true
    echo "--- vm log ---"; tail -n 80 "$WORK/mtls-ok.log" >&2 || true
    exit 1
fi
assert_ns_cmdline_clean "$TLS_PORT" "$APP_PW" "$OWNER_PW" "$API_KEY" "$CLIENT_KEY_B64" "$CLIENT_KEY_LINE" \
    "$CLIENT_CERT_B64" "DATABASE_CLIENT_KEY=" "DATABASE_CLIENT_CERT="
check "the tables are made over mutual TLS" 200 "$(status "$base/notes")"
check "the proxy verified the client certificate" yes \
    "$(grep -q 'proxy\[mtls\]: client certificate verified (CN=notes_hermit_app)' "$WORK/proxy.log" && echo yes || echo no)"
kill "$vm_pid" 2>/dev/null || true
pkill -f "hostfwd=tcp::$TLS_PORT-" 2>/dev/null || true
wait "$vm_pid" 2>/dev/null || true
vm_pid=""
assert_no_secrets_leaked "$WORK/mtls-ok.log"
if [ "$failures" -gt 0 ]; then
    echo "hermit: client certificate test had $failures failure(s)" >&2
    tail -n 60 "$WORK/mtls-ok.log" >&2 || true
    exit 1
fi

echo "=== 5c. A client certificate without its key fails at startup ==="
export DATABASE_CLIENT_CERT="$CLIENT_CERT_B64"
run_negative_tls_test \
    "mtls-no-key" \
    "requires both a certificate chain and a private key" \
    "$WORK/mtls-no-key.log" \
    "$WORK/notes-with-ca" \
    15434
unset DATABASE_CLIENT_CERT

echo "hermit: DNS + TLS positive and negative tests passed"
EOF

WORK="$work" PUNK="$punk" TLS_PORT="$tls_port" CA_B64="$ca_b64" \
    CLIENT_CERT_B64="$client_cert_b64" CLIENT_KEY_B64="$client_key_b64" CLIENT_KEY_LINE="$client_key_line" \
    OWNER_AUTH="$owner_auth" APP_PW="$app_pw" OWNER_PW="$owner_pw" API_KEY="$api_key" \
    unshare -U -r -m -n sh "$work/run_tls_tests.sh"

echo "=== 6. Secret channel negative and one-shot revocation checks ==="
loader_bin="$hermit_target_dir/hermit-loader-x86_64-f9ae41b253ab3418ae0080bdf5276cbdff9492ac-warn"
secrets_bin="$root/zig-out/libexec/punk-secrets"
test -f "$loader_bin"
test -x "$secrets_bin"
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"

run_secret_failure_vm() {
    label=$1
    expected_text=$2
    append_args=$3
    netdev_args=$4
    logfile="$work/neg-$label.log"
    # shellcheck disable=SC2086
    if timeout 60 qemu-system-x86_64 $accel \
        -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
        -smp 1 -m 256M -display none -serial stdio \
        -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
        -kernel "$loader_bin" -initrd "$work/notes-no-ca" \
        -append "$append_args" \
        -netdev "$netdev_args" \
        -device virtio-net-pci,netdev=net0,disable-legacy=on > "$logfile" 2>&1
    then
        echo "FAIL [$label] expected VM startup failure" >&2
        tail -n 60 "$logfile" >&2 || true
        exit 1
    fi
    assert_no_secrets_leaked "$logfile"
    if ! grep -Fq "$expected_text" "$logfile"; then
        echo "FAIL [$label] expected '$expected_text' in $logfile" >&2
        tail -n 60 "$logfile" >&2 || true
        exit 1
    fi
    echo "ok   [$label] failed closed without leaking secrets"
}

run_secret_failure_vm \
    "append-rejected" \
    "DATABASE_URL must not be passed on Hermit's kernel command line" \
    "env=DATABASE_URL=postgres://notes_hermit_app:$app_pw@10.0.2.2:$pg_port/notes_hermit?sslmode=disable env=PORT=$port" \
    "user,id=net0"

run_secret_failure_vm \
    "missing-channel-url" \
    "PUNK_SECRETS_URL is not set" \
    "env=PORT=$port" \
    "user,id=net0"

# One-shot socket permissions (0600), 200 OK on first fetch, unlink on accept, 410 Gone on retry,
# and fail-closed startup when booted against a revoked secret channel.
sec_dir="$work/sec"
mkdir -p "$sec_dir"
chmod 700 "$sec_dir"
(
    printf 'DATABASE_URL=postgres://notes_hermit_app:%s@10.0.2.2:%s/notes_hermit?sslmode=disable\000DATABASE_OWNER_URL=postgres://%s@10.0.2.2:%s/notes_hermit?sslmode=disable\000API_KEY=%s\000' \
        "$app_pw" "$pg_port" "$owner_auth" "$pg_port" "$api_key" |
        exec "$secrets_bin" serve --ready-file "$sec_dir/ready" "$sec_dir/s.sock"
) &
sec_pid=$!
for _ in $(seq 100); do
    [ -f "$sec_dir/ready" ] && break
    sleep 0.05
done
test -f "$sec_dir/ready"
sec_pid=$(cat "$sec_dir/ready")
[ "$(stat -c '%a' "$sec_dir/s.sock")" = 600 ]
echo "ok   [secret-socket] created with 0600 permissions inside 0700 dir"

first_resp=$(printf 'GET /secrets HTTP/1.1\r\nHost: 10.0.2.100\r\nConnection: close\r\n\r\n' | "$secrets_bin" bridge "$sec_dir/s.sock")
printf '%s' "$first_resp" | grep -Fq "HTTP/1.1 200 OK"
printf '%s' "$first_resp" | grep -Fq "$app_pw"
wait "$sec_pid" 2>/dev/null || true
test ! -e "$sec_dir/s.sock"
echo "ok   [secret-revocation] socket unlinked immediately after first fetch"

second_resp=$(printf 'GET /secrets HTTP/1.1\r\nHost: 10.0.2.100\r\nConnection: close\r\n\r\n' | "$secrets_bin" bridge "$sec_dir/s.sock")
printf '%s' "$second_resp" | grep -Fq "HTTP/1.1 410 Gone"
echo "ok   [secret-revocation] second fetch returned HTTP 410 Gone"

cat > "$sec_dir/bridge" <<EOF
#!/bin/sh
exec '$secrets_bin' bridge '$sec_dir/s.sock'
EOF
chmod 700 "$sec_dir/bridge"

run_secret_failure_vm \
    "revoked-bundle-410" \
    "HTTP status 410" \
    "env=PORT=$port env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" \
    "user,id=net0,guestfwd=tcp:10.0.2.100:80-cmd:$sec_dir/bridge"

rm -f "$sec_dir/ready"
(exec "$secrets_bin" serve --ready-file "$sec_dir/ready" "$sec_dir/s.sock" < /dev/null) &
sec_pid=$!
for _ in $(seq 100); do
    [ -f "$sec_dir/ready" ] && break
    sleep 0.05
done
test -f "$sec_dir/ready"
run_secret_failure_vm \
    "missing-required-key" \
    "DATABASE_URL is missing from the secret bundle" \
    "env=PORT=$port env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" \
    "user,id=net0,guestfwd=tcp:10.0.2.100:80-cmd:$sec_dir/bridge"
kill "$(cat "$sec_dir/ready")" 2>/dev/null || true
rm -rf "$sec_dir"

echo "hermit: the notes API runs as a unikernel (plaintext and TLS over DNS)"

echo "=== Notes with JWT settings as a Hermit unikernel ==="
jwt_app_pw=app7e9d
jwt_owner_pw=own4c2f
psql -v ON_ERROR_STOP=1 -q "$PUNK_TEST_POSTGRES" \
    -c "DO \$\$ BEGIN CREATE ROLE nu LOGIN PASSWORD '$jwt_app_pw';
        EXCEPTION WHEN duplicate_object THEN ALTER ROLE nu LOGIN PASSWORD '$jwt_app_pw'; END \$\$" \
    -c "DO \$\$ BEGIN CREATE ROLE nuo LOGIN PASSWORD '$jwt_owner_pw';
        EXCEPTION WHEN duplicate_object THEN ALTER ROLE nuo LOGIN PASSWORD '$jwt_owner_pw'; END \$\$"
PGOPTIONS=--client-min-messages=warning psql -v ON_ERROR_STOP=1 -q "$PUNK_TEST_POSTGRES" \
    -c "DROP DATABASE IF EXISTS nu" \
    -c "CREATE DATABASE nu OWNER nuo"
psql -v ON_ERROR_STOP=1 -q "${PUNK_TEST_POSTGRES%/*}/nu" \
    -c "ALTER SCHEMA public OWNER TO nuo"

jwt_key=notes-users-test-key-012345678901
log="$work/notes-users.log"
(
    cd "$root/examples/tutorial/notes-users/.punk/host"
    unset DATABASE_CA
    PUNK="$punk" PORT=$port JWT_KEY="$jwt_key" JWT_ISSUER=t JWT_AUDIENCE=n \
        DATABASE_URL="postgres://nu:$jwt_app_pw@10.0.2.2:$pg_port/nu?sslmode=disable" \
        DATABASE_OWNER_URL="postgres://nuo:$jwt_owner_pw@10.0.2.2:$pg_port/nu?sslmode=disable" \
        exec sh unikernel.sh
) > "$log" 2>&1 &
pid=$!

started=$(date +%s)
while before_deadline; do
    if body=$(curl -fsS -m 1 "http://localhost:$port/notes" 2>/dev/null) && [ "$body" = '[]' ]; then
        assert_qemu_cmdline_clean "$port" "$jwt_key" "$jwt_app_pw" "$jwt_owner_pw" "JWT_KEY=" "DATABASE_URL=" "DATABASE_OWNER_URL="
        assert_no_secrets_leaked "$log"
        if grep -Fq -e "$jwt_key" -e "$jwt_app_pw" -e "$jwt_owner_pw" "$log"; then
            echo "hermit: FAIL: a notes-users credential leaked into the guest log" >&2
            exit 1
        fi
        echo "ok   [notes-users] GET /notes returned an empty list"
        exit 0
    fi
    if grep -Fq '[LOADER] panicked' "$log"; then break; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
gave_up "the notes-users API did not return an empty list" "http://localhost:$port/notes" "$started" "$log" >&2
exit 1
