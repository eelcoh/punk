#!/bin/sh
# Exercise the Mongo shortener through HTTP against a QEMU-visible replica set.
set -eu

root=$(pwd)
if [ -x "$root/zig-out/bin/punk" ]; then
    export PUNK="$root/zig-out/bin/punk"
fi
: "${MONGO_URL:?set MONGO_URL to the Mongo replica set as seen from QEMU}"
port=${PORT:-8090}
base=http://localhost:$port
tmp=$(mktemp -d)
log="$tmp/log"
pid=""
hermit_target_dir="$root/examples/shortener-mongo/.punk/host/target"
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) hermit_target_dir="$CARGO_TARGET_DIR" ;;
        *) hermit_target_dir="$root/examples/shortener-mongo/.punk/host/$CARGO_TARGET_DIR" ;;
    esac
fi

(
    PORT=$port BASE_URL=$base MONGO_DATABASE=${MONGO_DATABASE:-shortener_hermit} \
        exec sh examples/shortener-mongo/.punk/host/unikernel.sh
) > "$log" 2>&1 &
pid=$!
cleanup() {
    result=$?
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
    pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
    if [ "$result" -ne 0 ] && [ -f "$log" ]; then tail -n 100 "$log"; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

ready=no
for _ in $(seq 900); do
    if curl -fs -o /dev/null -m 1 "$base/readyz"; then ready=yes; break; fi
    kill -0 "$pid" || exit 1
    sleep 1
done
[ "$ready" = yes ] || { echo "Hermit Mongo shortener did not become ready"; exit 1; }

python3 - "$port" "$MONGO_URL" <<'PY'
import os
import pathlib
import sys

port, mongo_url = sys.argv[1], sys.argv[2]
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
    if f"hostfwd=tcp::{port}-" not in joined:
        continue
    matched.append(joined)

assert matched, f"no live qemu-system-x86_64 found for port {port}"
for cmdline in matched:
    assert "env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" in cmdline, f"missing PUNK_SECRETS_URL in {cmdline}"
    assert "MONGO_URL=" not in cmdline, f"MONGO_URL= leaked into /proc/<pid>/cmdline"
    assert mongo_url not in cmdline, f"MONGO_URL value leaked into /proc/<pid>/cmdline"
print("ok   [hermit-mongo cmdline] PUNK_SECRETS_URL set, MONGO_URL absent from /proc/<pid>/cmdline")
PY

check() {
    step=$1
    expected=$2
    shift 2
    echo "Checking $step"
    # Software-emulated QEMU can take several Mongo monitoring intervals to
    # finish a request. Allow it to return the server's own status.
    actual=$(curl -sS -m 90 -D "$tmp/headers" -o "$tmp/body" -w '%{http_code}' "$@")
    if [ "$actual" != "$expected" ]; then
        echo "Expected HTTP $expected, got $actual"
        cat "$tmp/body"
        exit 1
    fi
}

url=https://example.com/hermit-mongo
check create 201 -X POST -d "$url" "$base/links"
short=$(cat "$tmp/body")
case "$short" in "$base/"?*) ;; *) echo "Unexpected short URL: $short"; exit 1 ;; esac
check redirect 302 "$short"
tr -d '\r' < "$tmp/headers" | grep -iFx "location: $url"
check remove 200 -X DELETE "$short"
check missing 404 "$short"
echo "Hermit shortener created, resolved, and removed a Mongo link"

kill "$pid"
pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=
for leaked in "MONGO_URL=" "$MONGO_URL" "bootargs =" "boot_info ="; do
    if grep -Fq "$leaked" "$log"; then
        echo "hermit-mongo: FAIL: '$leaked' leaked into VM log" >&2
        exit 1
    fi
done

echo "Checking that Hermit rejects MongoDB SRV at startup without logging credentials"
srv_pw="mongo-srv-secret-4d8a"
if PORT=$port HERMIT_SKIP_BUILD=1 MONGO_URL="mongodb+srv://mongo_user:$srv_pw@unused.invalid/" \
    timeout 90 sh examples/shortener-mongo/.punk/host/unikernel.sh > "$log" 2>&1
then
    echo "Expected an SRV startup failure"
    exit 1
fi
grep -F "SRV isn't supported on Hermit; list the replica-set hosts" "$log"
for leaked in "$srv_pw" "bootargs =" "boot_info ="; do
    if grep -Fq "$leaked" "$log"; then
        echo "hermit-mongo: FAIL: '$leaked' leaked into SRV failure VM log" >&2
        exit 1
    fi
done

echo "Checking that Hermit rejects MONGO_URL on -append without leaking values"
loader="$hermit_target_dir/hermit-loader-x86_64-f9ae41b253ab3418ae0080bdf5276cbdff9492ac-warn"
binary="$hermit_target_dir/x86_64-unknown-hermit/release/punk-shortener-mongo"
append_pw="mongo-append-secret-9e21"
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"
# shellcheck disable=SC2086
if timeout 60 qemu-system-x86_64 $accel \
    -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
    -smp 1 -m 256M -display none -serial stdio \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -kernel "$loader" -initrd "$binary" \
    -append "env=MONGO_URL=mongodb://mongo_user:$append_pw@10.0.2.2:27017/ env=PORT=$port" \
    -netdev "user,id=net0" \
    -device virtio-net-pci,netdev=net0,disable-legacy=on > "$log" 2>&1
then
    echo "Expected -append MONGO_URL startup failure"
    exit 1
fi
grep -F "MONGO_URL must not be passed on Hermit's kernel command line" "$log"
if grep -Fq "$append_pw" "$log"; then
    echo "hermit-mongo: FAIL: secret leaked into -append rejection log" >&2
    exit 1
fi
