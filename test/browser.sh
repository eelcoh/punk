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
build test/browser/reorder reorder
build test/browser/dialogs dialogs
# The app `punk new browser` makes, a small form.
(cd "$work" && "$punk" new browser form > /dev/null && cd form && "$punk" build > "$work/form.log" 2>&1) || fail "punk new browser: $(cat "$work/form.log")"

# The conformance fixtures of test/ui, written for the tui platform, as
# browser apps: the same view and update code, with the browser's keys
# module in place of the terminal's and no `Cmd.quit` (a page doesn't
# quit). The rest of each app is unchanged.
ui() {
    mkdir -p "$work/ui-$1/src"
    cp test/ui/$1/src/*.punk "$work/ui-$1/src/"
    sed -i.orig -e 's/^import Platform\.Tui as Tui$/import Platform.Browser as Tui/' -e 's/Cmd\.quit/Cmd.none/g' "$work/ui-$1/src/Main.punk"
    rm -f "$work/ui-$1/src/Main.punk.orig"
    printf '[app]\nname = "ui-%s"\nplatform = "browser"\n' "$1" > "$work/ui-$1/punk.toml"
    (cd "$work/ui-$1" && "$punk" build > "$work/ui-$1.log" 2>&1) || fail "punk build of test/ui/$1 as a browser app failed: $(cat "$work/ui-$1.log")"
}
for app in inputs nested-edit layout; do
    ui "$app"
done

site="$work/site"
mkdir "$site"
cp "$work/counter/build/browser.mjs" "$work/counter/build/browser.css" "$site/"
cp "$work/counter/build/app.wasm" "$site/counter.wasm"
cp "$work/hostile/build/app.wasm" "$site/hostile.wasm"
cp "$work/reorder/build/app.wasm" "$site/reorder.wasm"
cp "$work/dialogs/build/app.wasm" "$site/dialogs.wasm"
cp "$work/form/build/app.wasm" "$site/form.wasm"
for app in inputs nested-edit layout; do
    cp "$work/ui-$app/build/app.wasm" "$site/ui-$app.wasm"
done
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

# The page `punk build` writes, under its own Content-Security-Policy: the
# app must draw with no violation (wasm compile, module scripts, browser.css,
# the shim's style writes). The same page with an inline <style> must fail,
# so the check can fail.
cp -R "$work/form/build" "$site/built"
cp -R "$work/form/build" "$site/built-inline"
sed -i.orig 's#</head>#<style>body { color: red }</style></head>#' "$site/built-inline/index.html"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/built/index.html" "$work/profile-built" app 2> "$work/console.log") ||
    fail "the page punk build writes: $verdict
$(cat "$work/console.log")"
if verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/built-inline/index.html" "$work/profile-inline" app 2> "$work/console.log"); then
    fail "an inline <style> passed the policy check: $verdict"
fi
case "$verdict" in
    *"CSP violation: style-src"*) ;;
    *) fail "an inline <style> should be a style-src violation: $verdict" ;;
esac

for suite in basic form reorder dialogs inputs nested-edit layout; do
    verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/page.html?suite=$suite" "$work/profile-$suite" 2> "$work/console.log") ||
        fail "$suite: $verdict
$(cat "$work/console.log")"
done
size=$(wc -c < "$work/counter/build/app.wasm")
echo "browser.sh: the counter, the injection fixture, keyed children, nested dialogs, the punk new form, test/ui inputs, nested-edit and layout, and the built page under its policy pass in $(basename "$chrome") (counter: $size bytes of wasm)"
