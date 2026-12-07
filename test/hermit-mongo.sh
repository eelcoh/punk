#!/bin/sh
# Exercise the Mongo shortener through HTTP against a QEMU-visible replica set.
set -eu

: "${MONGO_URL:?set MONGO_URL to the Mongo replica set as seen from QEMU}"
port=${PORT:-8090}
base=http://localhost:$port
tmp=$(mktemp -d)
PORT=$port BASE_URL=$base MONGO_DATABASE=${MONGO_DATABASE:-shortener_hermit} \
    sh examples/shortener-mongo/server/unikernel.sh > "$tmp/log" 2>&1 &
pid=$!
cleanup() {
    result=$?
    kill "$pid" 2>/dev/null || true
    if [ "$result" -ne 0 ]; then tail -n 100 "$tmp/log"; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

for _ in $(seq 900); do
    if curl -s -o /dev/null -m 1 "$base/"; then break; fi
    kill -0 "$pid" || exit 1
    sleep 1
done

check() {
    expected=$1
    shift
    actual=$(curl -sS -m 10 -D "$tmp/headers" -o "$tmp/body" -w '%{http_code}' "$@")
    if [ "$actual" != "$expected" ]; then
        echo "Expected HTTP $expected, got $actual"
        cat "$tmp/body"
        exit 1
    fi
}

url=https://example.com/hermit-mongo
check 201 -X POST -d "$url" "$base/links"
short=$(cat "$tmp/body")
case "$short" in "$base/"?*) ;; *) echo "Unexpected short URL: $short"; exit 1 ;; esac
check 302 "$short"
tr -d '\r' < "$tmp/headers" | grep -iFx "location: $url"
check 200 -X DELETE "$short"
check 404 "$short"
echo "Hermit shortener created, resolved, and removed a Mongo link"
