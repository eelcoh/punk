#!/bin/sh
# Exercise the Mongo shortener through HTTP against a QEMU-visible replica set.
set -eu

: "${MONGO_URL:?set MONGO_URL to the Mongo replica set as seen from QEMU}"
port=${PORT:-8090}
base=http://localhost:$port
tmp=$(mktemp -d)
PORT=$port BASE_URL=$base MONGO_DATABASE=${MONGO_DATABASE:-shortener_hermit} \
    sh examples/shortener-mongo/.punk/host/unikernel.sh > "$tmp/log" 2>&1 &
pid=$!
cleanup() {
    result=$?
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
    if [ "$result" -ne 0 ]; then tail -n 100 "$tmp/log"; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

ready=no
for _ in $(seq 900); do
    if curl -s -o /dev/null -m 1 "$base/"; then ready=yes; break; fi
    kill -0 "$pid" || exit 1
    sleep 1
done
[ "$ready" = yes ] || { echo "Hermit Mongo shortener did not become ready"; exit 1; }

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
wait "$pid" 2>/dev/null || true
pid=
for leaked in "bootargs =" "boot_info ="; do
    if grep -Fq "$leaked" "$tmp/log"; then
        echo "hermit-mongo: FAIL: '$leaked' leaked into VM log" >&2
        exit 1
    fi
done

echo "Checking that Hermit rejects MongoDB SRV at startup without logging credentials"
srv_pw="mongo-srv-secret-4d8a"
if PORT=$port MONGO_URL="mongodb+srv://mongo_user:$srv_pw@unused.invalid/" \
    timeout 90 sh examples/shortener-mongo/.punk/host/unikernel.sh > "$tmp/log" 2>&1
then
    echo "Expected an SRV startup failure"
    exit 1
fi
grep -F "SRV isn't supported on Hermit; list the replica-set hosts" "$tmp/log"
for leaked in "$srv_pw" "bootargs =" "boot_info ="; do
    if grep -Fq "$leaked" "$tmp/log"; then
        echo "hermit-mongo: FAIL: '$leaked' leaked into SRV failure VM log" >&2
        exit 1
    fi
done
