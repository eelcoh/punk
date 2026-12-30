#!/bin/sh
# The browser platform (ADR 0027, #297) in a real browser: builds
# examples/browser-counter, the injection fixture test/browser/hostile and
# the other fixtures, serves them with the platform's shim on localhost
# (test/browser/server.py, which also answers the HTTP fixture's requests,
# on a second port too), and runs test/browser/check.mjs in headless Chrome
# or Chromium. test/browser/run.mjs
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
other=""
shelf=""
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2> /dev/null || true; fi
    if [ -n "$other" ]; then kill "$other" 2> /dev/null || true; fi
    if [ -n "$shelf" ]; then kill "$shelf" 2> /dev/null || true; fi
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

# The shim's URL rule for links and images, against the compiler's cases.
node test/browser/urls.mjs || fail "the shim's URL rule fails src/punk/url_cases.json"

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}
port=$(free_port)
port2=$(free_port)

build() {
    cp -R "$1" "$work/$2"
    rm -rf "$work/$2/build"
    (cd "$work/$2" && "$punk" build > "$work/$2.log" 2>&1) || fail "punk build of $1 failed: $(cat "$work/$2.log")"
}
build examples/browser-counter counter
build test/browser/hostile hostile
build test/browser/reorder reorder
build test/browser/dialogs dialogs
build test/browser/nav nav
build test/browser/viewport viewport
build test/browser/storage storage
build test/browser/clipboard clipboard
build test/browser/fonts fonts
build test/browser/links links
build test/browser/root-height root-height
# Images from the page's own origin ([assets]) and nowhere else (#364).
grep -q "img-src 'self';" "$work/fonts/build/index.html" || fail "the fonts fixture's page doesn't allow img-src 'self' only"
build examples/markdown-preview markdown
build examples/tutorial/bookshelf bookshelf
# A bare `Success` of the app's own type and of RemoteData in one module:
# Roc picks each by its type. Built only.
build test/browser/tags tags
# The HTTP fixture may call its own origin and the second server, as
# localhost; 127.0.0.1 on that port is an origin it may not reach.
cp -R test/browser/http "$work/http"
rm -rf "$work/http/build"
sed -i.orig "s#^allow = \[\"self\"\]#allow = [\"self\", \"http://localhost:$port2\"]#" "$work/http/punk.toml"
grep -q "localhost:$port2" "$work/http/punk.toml" || fail "could not add the second origin to the HTTP fixture's punk.toml"
(cd "$work/http" && "$punk" build > "$work/http.log" 2>&1) || fail "punk build of test/browser/http failed: $(cat "$work/http.log")"
grep -q "connect-src 'self' http://localhost:$port2;" "$work/http/build/index.html" || fail "the HTTP fixture's page doesn't allow its origins in connect-src"
grep -q "allow: \[\"self\", \"http://localhost:$port2\"\]" "$work/http/build/start.mjs" || fail "the HTTP fixture's start.mjs doesn't pass its origins"
# A literal URL whose origin isn't allowed is P501 (ADR 0030).
cp -R "$work/http" "$work/http-p501"
sed -i.orig 's#"/api/items"#"https://elsewhere.example/api/items"#' "$work/http-p501/src/Main.punk"
if (cd "$work/http-p501" && "$punk" check src/Main.punk > "$work/http-p501.log" 2>&1); then
    fail "a request to an origin outside allow passed punk check"
fi
grep -q "doesn't allow outbound HTTP to \"https://elsewhere.example\"" "$work/http-p501.log" || fail "a request outside allow should be P501: $(cat "$work/http-p501.log")"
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
    # The clock, when the fixture reads it (a page may, #470).
    if grep -q '^clock = true' "test/ui/$1/punk.toml"; then printf '\n[capabilities]\nclock = true\n' >> "$work/ui-$1/punk.toml"; fi
    (cd "$work/ui-$1" && "$punk" build > "$work/ui-$1.log" 2>&1) || fail "punk build of test/ui/$1 as a browser app failed: $(cat "$work/ui-$1.log")"
}
for app in inputs radio region nested-edit layout text-inputs time styling; do
    ui "$app"
done

site="$work/site"
mkdir "$site"
cp "$work/counter/build/browser.mjs" "$work/counter/build/browser.css" "$site/"
cp "$work/counter/build/app.wasm" "$site/counter.wasm"
cp "$work/hostile/build/app.wasm" "$site/hostile.wasm"
cp "$work/reorder/build/app.wasm" "$site/reorder.wasm"
cp "$work/dialogs/build/app.wasm" "$site/dialogs.wasm"
cp "$work/nav/build/app.wasm" "$site/nav.wasm"
cp "$work/viewport/build/app.wasm" "$site/viewport.wasm"
cp "$work/storage/build/app.wasm" "$site/storage.wasm"
cp "$work/markdown/build/app.wasm" "$site/markdown.wasm"
cp "$work/root-height/build/app.wasm" "$site/root-height.wasm"
grep -q 'storage: "punk:storage:"' "$work/storage/build/start.mjs" || fail "the storage fixture's start.mjs doesn't pass its prefix"
grep -q "storage: null" "$work/counter/build/start.mjs" || fail "an app without storage = true gets a prefix in start.mjs"
cp "$work/form/build/app.wasm" "$site/form.wasm"
for app in inputs radio region nested-edit layout text-inputs time styling; do
    cp "$work/ui-$app/build/app.wasm" "$site/ui-$app.wasm"
done
cp test/browser/page.html test/browser/check.mjs "$site/"
# punk build writes the page an app ships with.
for file in index.html start.mjs browser.mjs browser.css app.wasm; do
    [ -s "$work/counter/build/$file" ] || fail "punk build didn't write build/$file"
done

# The HTTP fixture as punk build wrote it, under its own policy, with the
# checks of check.mjs added (from the same origin, which the policy allows).
cp -R "$work/http/build" "$site/http-app"
sed -i.orig -e 's#</head>#<script type="module" src="../check.mjs"></script></head>#' -e 's#<body>#<body><pre id="verdict">RUNNING</pre>#' "$site/http-app/index.html"
# The fonts fixture as punk build wrote it (#366), under its own policy.
[ -s "$work/fonts/build/fonts/PunkTest.woff2" ] || fail "punk build didn't copy the font of [fonts] into build/fonts/"
grep -q '@font-face { font-family: "Punk Test"; src: url("fonts/PunkTest.woff2") format("woff2"); font-weight: 400; font-style: normal;' "$work/fonts/build/fonts.css" || fail "build/fonts.css doesn't declare the font: $(cat "$work/fonts/build/fonts.css")"
cp -R "$work/fonts/build" "$site/fonts-app"
sed -i.orig -e 's#</head>#<script type="module" src="../check.mjs"></script></head>#' -e 's#<body>#<body><pre id="verdict">RUNNING</pre>#' "$site/fonts-app/index.html"
# A font that is a URL, or a file that isn't the font it says, stops it.
cp -R test/browser/fonts "$work/fonts-url"
sed -i.orig 's#^"fonts/PunkTest.woff2"#"https://fonts.example.com/Inter.woff2"#' "$work/fonts-url/punk.toml"
if (cd "$work/fonts-url" && "$punk" build > "$work/fonts-url.log" 2>&1); then fail "a font URL in [fonts] passed punk build"; fi
grep -q "a font is a file in the project, not a URL" "$work/fonts-url.log" || fail "a font URL should be refused: $(cat "$work/fonts-url.log")"
cp -R test/browser/fonts "$work/fonts-fake"
echo "<script>" > "$work/fonts-fake/fonts/PunkTest.woff2"
if (cd "$work/fonts-fake" && "$punk" build > "$work/fonts-fake.log" 2>&1); then fail "a file that isn't a font passed punk build"; fi
grep -q "is not a woff2 font file" "$work/fonts-fake.log" || fail "a file that isn't a font should be refused: $(cat "$work/fonts-fake.log")"
# The links fixture as punk build wrote it (#364), under its own policy:
# its assets copied, and its image origins in img-src.
[ -s "$work/links/build/assets/flags/nl.svg" ] || fail "punk build didn't copy [assets] into build/assets/"
grep -q "img-src 'self' https://crests.example.com;" "$work/links/build/index.html" || fail "the links fixture's page doesn't allow its image origins"
grep -q 'links: \["https://en.wikipedia.org"\], mailto: true, images: \["https://crests.example.com"\]' "$work/links/build/start.mjs" || fail "start.mjs doesn't pass the links fixture's links and images"
cp -R "$work/links/build" "$site/links-app"
sed -i.orig -e 's#</head>#<script type="module" src="../check.mjs"></script></head>#' -e 's#<body>#<body><pre id="verdict">RUNNING</pre>#' "$site/links-app/index.html"
# The clipboard fixture as punk build wrote it (#610), and no clipboard for
# an app that doesn't ask for it.
grep -q "clipboard: true" "$work/clipboard/build/start.mjs" || fail "the clipboard fixture's start.mjs doesn't allow the clipboard"
grep -q "clipboard: false" "$work/counter/build/start.mjs" || fail "an app without clipboard = true gets the clipboard in start.mjs"
cp -R "$work/clipboard/build" "$site/clipboard-app"
sed -i.orig -e 's#</head>#<script type="module" src="../check.mjs"></script></head>#' -e 's#<body>#<body><pre id="verdict">RUNNING</pre>#' "$site/clipboard-app/index.html"
# A literal URL punk.toml doesn't allow is P501, for links and for images.
p501() {
    rm -rf "$work/links-p501"
    cp -R test/browser/links "$work/links-p501"
    rm -rf "$work/links-p501/build"
    sed -i.orig "$1" "$work/links-p501/src/Main.punk"
    if (cd "$work/links-p501" && "$punk" build > "$work/links-p501.log" 2>&1); then fail "$2 passed punk build"; fi
    grep -q "P501" "$work/links-p501.log" || fail "$2 should be P501: $(cat "$work/links-p501.log")"
}
p501 's#"\#/home"#"javascript:alert(1)"#' "a javascript: link"
p501 's#"https://en.wikipedia.org/wiki/Punk_rock"#"https://evil.example/"#' "a link to an origin outside allow"
p501 's#"assets/flags/nl.svg"#"/assets/flags/nl.svg"#' "an image path with a / in front"
p501 's#"assets/flags/nl.svg"#"https://evil.example/nl.svg"#' "an image from an origin outside allow"
cp -R test/browser/links "$work/links-nomail"
rm -rf "$work/links-nomail/build"
sed -i.orig 's#^mailto = true##' "$work/links-nomail/punk.toml"
if (cd "$work/links-nomail" && "$punk" build > "$work/links-nomail.log" 2>&1); then fail "a mailto: link without mailto = true passed punk build"; fi
grep -q "add 'mailto = true' under \[capabilities.links\]" "$work/links-nomail.log" || fail "a mailto: link needs mailto = true: $(cat "$work/links-nomail.log")"
# examples/tutorial/bookshelf as the tutorial serves it: build/ with the
# example's api/ beside it, on its own origin, under its own policy.
port3=$(free_port)
cp -R examples/tutorial/bookshelf/api "$work/bookshelf/build/api"
cp test/browser/check.mjs "$work/bookshelf/build/"
sed -i.orig -e 's#</head>#<script type="module" src="check.mjs"></script></head>#' -e 's#<body>#<body><pre id="verdict">RUNNING</pre>#' "$work/bookshelf/build/index.html"
python3 -m http.server "$port3" --bind 127.0.0.1 --directory "$work/bookshelf/build" > "$work/server3.log" 2>&1 &
shelf=$!
python3 test/browser/server.py "$port" "$site" > "$work/server.log" 2>&1 &
server=$!
python3 test/browser/server.py "$port2" "$site" > "$work/server2.log" 2>&1 &
other=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$port/page.html'); urllib.request.urlopen('http://127.0.0.1:$port2/api/log'); urllib.request.urlopen('http://127.0.0.1:$port3/index.html')" 2> /dev/null; then break; fi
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

for suite in basic form reorder dialogs inputs radio region nested-edit layout text-inputs styling storage markdown root-height viewport; do
    verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/page.html?suite=$suite" "$work/profile-$suite" 2> "$work/console.log") ||
        fail "$suite: $verdict
$(cat "$work/console.log")"
done
# Time.here in a browser whose zone has summer time (#365).
verdict=$(TZ=Europe/Amsterdam node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/page.html?suite=time" "$work/profile-time" 2> "$work/console.log") ||
    fail "time: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/page.html?suite=nav#/start" "$work/profile-nav" 2> "$work/console.log") ||
    fail "nav: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/fonts-app/index.html?suite=fonts" "$work/profile-fonts" 2> "$work/console.log") ||
    fail "fonts: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/links-app/index.html?suite=links" "$work/profile-links" 2> "$work/console.log") ||
    fail "links: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/clipboard-app/index.html?suite=clipboard" "$work/profile-clipboard" 2> "$work/console.log") ||
    fail "clipboard: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port3/index.html?suite=bookshelf" "$work/profile-bookshelf" 2> "$work/console.log") ||
    fail "bookshelf: $verdict
$(cat "$work/console.log")"
verdict=$(node test/browser/run.mjs "$chrome" "http://127.0.0.1:$port/http-app/index.html?suite=http&other=http://localhost:$port2&denied=http://127.0.0.1:$port2" "$work/profile-http" 2> "$work/console.log") ||
    fail "http: $verdict
$(cat "$work/console.log")"
size=$(wc -c < "$work/counter/build/app.wasm")
echo "browser.sh: the counter, the injection fixture, keyed children, nested dialogs, the punk new form, test/ui inputs, radio groups, states and regions, nested-edit, layout, text-inputs, styling and time, HTTP requests, fragment routes and scrolling, the size of the window, storage, the clipboard, the app's own fonts, links and images, Markdown, the bookshelf example, and the built page under its policy pass in $(basename "$chrome") (counter: $size bytes of wasm)"
