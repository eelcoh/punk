#!/bin/sh
# Tries a packed release as a user would: installs it with install.sh into a
# fresh folder, scaffolds apps and a package with `punk new`, runs the cli
# app and the package tests, and checks the other apps. Run after package.sh:
#
#     sh tools/release/try.sh dist/punk-v0.1.0-linux-x86_64.tar.gz
set -eu

linux_smoke=no
if [ "${1:-}" = --linux-smoke ]; then
    linux_smoke=yes
    shift
    test "$(getconf GNU_LIBC_VERSION)" = 'glibc 2.36'
fi
archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

PUNK_ARCHIVE=$archive PUNK_HOME="$work/punk" PUNK_BIN_DIR="$work/bin" sh "$root/install.sh"
punk="$work/bin/punk"
"$punk" version
# `version` is answered by the shell launcher; also execute the compiler.
"$work/punk/current/libexec/punk" --help > /dev/null

cd "$work"
"$punk" new cli hello
(
    cd hello
    out=$("$punk" run 2>&1)
    [ "$out" = "Hello, world!" ] || { echo "try.sh: hello says \"$out\""; exit 1; }
    [ "$("$punk" run -- 'Ada Lovelace')" = "Hello, Ada Lovelace!" ]
    [ "$("$punk" run -- --name 'Ada Lovelace')" = "Hello, Ada Lovelace!" ]
    "$punk" build
    [ "$(./build/hello)" = "Hello, world!" ]
    [ "$(./build/hello Ada)" = "Hello, Ada!" ]
    "$punk" test src/Main.punk
    # shellcheck disable=SC2094 # Output goes to a different file.
    "$punk" fmt --stdin --path src/Main.punk < src/Main.punk > "$work/formatted.punk"
    cmp src/Main.punk "$work/formatted.punk"
)

if [ "$linux_smoke" = yes ]; then
    # Execute both Rust release tools as well. Loading must succeed even when
    # they reject the intentionally incomplete input (no Rust installed here).
    for tool in punk-render-query punk-microvm; do
        if "$work/punk/current/libexec/$tool" > "$work/$tool.log" 2>&1; then
            :
        else
            code=$?
            [ "$code" -lt 126 ] || { cat "$work/$tool.log" >&2; exit 1; }
        fi
        if grep -Eq 'GLIBC_[0-9.]+.*not found|error while loading shared libraries' "$work/$tool.log"; then
            cat "$work/$tool.log" >&2
            exit 1
        fi
    done
    echo "try.sh: Debian 12 release tools and CLI scaffold pass"
    exit 0
fi

# The WebAssembly platforms: their hosts, shim and loaders come with the
# release, so building needs neither Rust nor a network.
"$punk" new browser my-page
(
    cd my-page
    "$punk" test
    "$punk" build
    for f in index.html app.wasm start.mjs browser.mjs browser.css _headers; do
        test -s "build/$f" || { echo "try.sh: punk build made no build/$f:"; ls build; exit 1; }
    done
)

"$punk" new text greeter
(
    cd greeter
    "$punk" test
    "$punk" build
    for f in greeter.wasm greeter.mjs greeter.cjs; do
        test -s "build/$f" || { echo "try.sh: punk build made no build/$f:"; ls build; exit 1; }
    done
)

"$punk" new package my-library
(
    cd my-library
    "$punk" check --schema punk.toml | grep -q 'src/main.roc is up to date'
    "$punk" test test/PackageTest.punk
    "$punk" docs | grep -Fxq 'forName : Str -> Str'
)
test -f my-library/AGENTS.md
test -f my-library/.claude/skills/punk-check-loop/SKILL.md

# A workspace is pinned to this release, and its record names it (ADR 0032).
"$punk" new workspace pool
(cd pool && "$punk" fmt --check && "$punk" check)

"$punk" new server hello-http
"$punk" check hello-http/src/Main.punk
(
    cd hello-http
    # A clean Cargo cache and offline flags ensure the archive provides
    # everything needed by the first build. The Rust toolchain is installed.
    export CARGO_HOME="$work/empty-cargo"
    # Refuse GitHub fetches independently of Cargo's offline setting.
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0=url.file:///nonexistent/punk-offline/.insteadOf
    export GIT_CONFIG_VALUE_0=https://github.com/
    # Recreate the untracked link as the launcher does for a fresh clone.
    rm .punk/host/vendor
    "$punk" build
    "$punk" test
)
test ! -e hello-http/src/schema.sql
test -f hello-http/.punk/host/Cargo.toml

"$punk" new server --db postgres my-notes
"$punk" check my-notes/src/Main.punk
test -f my-notes/src/schema.sql
test -f my-notes/.punk/capabilities.json
grep -qF 'punk-server = { path = "vendor/platforms/server/host" }' my-notes/.punk/host/Cargo.toml ||
    { echo "try.sh: the server crate doesn't use the release's vendored source:"; grep punk-server my-notes/.punk/host/Cargo.toml; exit 1; }
for f in AGENTS.md .claude/skills/punk-check-loop/SKILL.md; do
    test -f "my-notes/$f" || { echo "try.sh: punk new made no $f:"; find my-notes -not -path '*/.git/*'; exit 1; }
done
grep -q "^ARG PUNK_VERSION=$(cat "$work/punk/current/VERSION")\$" my-notes/Dockerfile ||
    { echo "try.sh: the Dockerfile doesn't install this release:"; grep PUNK_VERSION my-notes/Dockerfile; exit 1; }
grep -q '^FROM rust:[0-9.]*-slim-trixie@sha256:[0-9a-f]\{64\} AS build$' my-notes/Dockerfile ||
    { echo "try.sh: the Dockerfile rust base image isn't pinned by digest:"; grep '^FROM ' my-notes/Dockerfile; exit 1; }
grep -q '^FROM gcr\.io/distroless/static-debian12:nonroot@sha256:[0-9a-f]\{64\}$' my-notes/Dockerfile ||
    { echo "try.sh: the Dockerfile distroless base image isn't pinned by digest:"; grep '^FROM ' my-notes/Dockerfile; exit 1; }

"$punk" new server --db mongo my-links
"$punk" check my-links/src/Main.punk
test -f my-links/src/mongo.json
test -f my-links/.punk/capabilities.json
grep -qF 'punk-server-mongo = { path = "vendor/platforms/server/mongo" }' my-links/.punk/host/Cargo.toml ||
    { echo "try.sh: the mongo server crate doesn't use the release's vendored source:"; grep punk-server-mongo my-links/.punk/host/Cargo.toml; exit 1; }

"$punk" new tui counter
test -f counter/.punk/host/Cargo.toml
"$punk" check counter/src/Main.punk
# Build the embedded UI against the archive's vendored TUI dependencies.
# Keep the scaffold's binary to link the library. The example build script
# checks the version of the command Cargo actually receives (#517).
"$punk" new tui embed-ui
(
    cd embed-ui
    unset PUNK
    ui="$root/examples/embed/ui"
    cp "$ui/punk.toml" .
    cp "$ui/src/Main.punk" src/
    cp "$ui/.punk/host/build.rs" .punk/host/
    cp "$ui/.punk/host/src/lib.rs" .punk/host/src/
    "$punk" check --schema src/Main.punk
    version=$(cat "$work/punk/current/VERSION")
    if PUNK_VERSION_PIN=wrong "$punk" build >pin.log 2>&1; then
        echo "try.sh: embedded host accepted the wrong compiler version" >&2
        exit 1
    fi
    grep -Fq "expected wrong, found $version (" pin.log || { cat pin.log >&2; exit 1; }
    PUNK_VERSION_PIN="$version" "$punk" build
    test -x build/embed-ui
)
echo "try.sh: $(basename "$archive") installs and its scaffolds check"
