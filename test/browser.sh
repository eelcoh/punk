#!/bin/sh
# The browser platform (ADR 0027, #297) in a real browser: builds
# examples/browser-counter and the injection fixture test/browser/hostile,
# serves them with the platform's shim on localhost, and runs
# test/browser/check.mjs in headless Chrome or Chromium. test/browser/run.mjs
# reads the page's verdict over the DevTools protocol with Node's built-in
# WebSocket, so no npm package is needed.
#
# Run from the repo root after `zig build` and `sh test/setup.sh` (which
# builds platforms/browser/targets/wasm32/host.wasm). CHROME names the
# browser when it isn't google-chrome, chromium or chromium-browser.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
server=""
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2> /dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT

fail() {
    echo "browser.sh: $*" >&2
    exit 1
}

chrome=${CHROME:-}
if [ -z "$chrome" ]; then
    for candidate in google-chrome chromium chromium-browser /opt/pw-browsers/chromium-*/chrome-linux/chrome; do
        if command -v "$candidate" > /dev/null 2>&1; then
            chrome=$candidate
            break
        fi
    done
fi
[ -n "$chrome" ] || fail "no Chrome or Chromium found: set CHROME"

build() {
    cp -R "$1" "$work/$2"
    rm -rf "$work/$2/build"
    (cd "$work/$2" && "$punk" build > "$work/$2.log" 2>&1) || fail "punk build of $1 failed: $(cat "$work/$2.log")"
}
build examples/browser-counter counter
build test/browser/hostile hostile

site="$work/site"
mkdir "$site"
cp "$work/counter/build/browser.mjs" "$work/counter/build/browser.css" "$site/"
cp "$work/counter/build/app.wasm" "$site/counter.wasm"
cp "$work/hostile/build/app.wasm" "$site/hostile.wasm"
cp test/browser/page.html test/browser/check.mjs "$site/"
# punk build writes the page an app ships with.
for file in index.html start.mjs browser.mjs browser.css app.wasm; do
    [ -s "$work/counter/build/$file" ] || fail "punk build didn't write build/$file"
done

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$site" > "$work/server.log" 2>&1 &
server=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$port/page.html')" 2> /dev/null; then break; fi
    sleep 0.5
done

verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/page.html" "$work/profile" 2> "$work/console.log") ||
    fail "$verdict
$(cat "$work/console.log")"
size=$(wc -c < "$work/counter/build/app.wasm")
echo "browser.sh: the counter and the injection fixture pass in $(basename "$chrome") (counter: $size bytes of wasm)"
