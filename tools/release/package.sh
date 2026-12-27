#!/bin/sh
# Packs a built punk into dist/punk-<version>-<os>-<arch>.tar.gz, the archive
# a release carries and install.sh unpacks. Run from the repo root after
# `zig build` and `sh test/setup.sh`:
#
#     sh tools/release/package.sh v0.1.0
#
# The archive holds, under punk-<version>-<os>-<arch>/:
#
#   bin/punk                    the command launcher
#   libexec/punk                the compiler
#   libexec/punk-fmt            the formatter for editor buffers
#   libexec/punk-project        project run and build commands
#   libexec/punk-secrets        one-shot QEMU secret channel for Hermit
#   libexec/punk-microvm        Linux only: the node's microVM runtime, containerd's
#                               BinaryName for the `punk` RuntimeClass (ADR 0020)
#   libexec/punk-docs           package API documentation
#   libexec/punk-pkg            package version checks and API diffs
#   libexec/punk-render-query   Postgres IR renderer for the compiler and `punk review`
#   platforms/cli/              the cli platform: its API and its prebuilt host
#                               (targets/<target>/), so cli apps need no Rust
#   platforms/text/             the text platform: its API, its prebuilt wasm
#                               host and the JavaScript loaders
#   platforms/browser/          the browser platform: its API, its prebuilt wasm
#                               host and the fixed DOM shim punk build copies
#   platforms/server/, tui/     their API; their hosts still build with cargo,
#                               per app (see each platform's README)
#   packages/json/              Json.Decode / Json.Encode
#   share/punk/llms.txt         the language reference for agents
#   share/punk/skills/          agent skills per task (skills/), when there are
#   share/punk/templates/       an AGENTS.md per platform (templates/), when there are
#   share/punk/new/             `punk new` (tools/new/), with the ambit commit
#                               and Rust toolchain the platforms use
#   README.md, VERSION
set -eu

version=${1:?usage: sh tools/release/package.sh <version>}

if ! test -x zig-out/libexec/punk-render-query; then
    echo "package.sh: missing executable punk-render-query. Build natively before packaging." >&2
    exit 1
fi

case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) echo "package.sh: no releases for $(uname -s)"; exit 1 ;;
esac
case "$(uname -m)" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) echo "package.sh: no releases for $(uname -m)"; exit 1 ;;
esac

name="punk-$version-$os-$arch"
test -x zig-out/bin/punk || { echo "package.sh: run 'zig build' first"; exit 1; }
ls platforms/cli/targets/*/libhost.a > /dev/null 2>&1 || { echo "package.sh: run 'sh test/setup.sh' first"; exit 1; }
test -f platforms/browser/targets/wasm32/host.wasm || { echo "package.sh: run 'sh test/setup.sh' first"; exit 1; }
test -f platforms/text/targets/wasm32/host.wasm || { echo "package.sh: run 'sh test/setup.sh' first"; exit 1; }

stage="dist/$name"
rm -rf "$stage" "dist/$name.tar.gz"
mkdir -p "$stage/bin" "$stage/libexec" "$stage/share/punk" "$stage/platforms" "$stage/packages"

cp zig-out/bin/punk "$stage/bin/punk"
cp zig-out/libexec/punk zig-out/libexec/punk-fmt zig-out/libexec/punk-review \
    zig-out/libexec/punk-project zig-out/libexec/punk-secrets \
    zig-out/libexec/punk-docs zig-out/libexec/punk-pkg \
    zig-out/libexec/punk-render-query "$stage/libexec/"
if [ "$os" = linux ]; then
    # The node's microVM runtime: the runtime every server binary carries, without an app.
    microvm_target=${PUNK_MICROVM_TARGET_DIR:-target/punk-microvm}
    cargo build --quiet --locked --release --manifest-path platforms/server/microvm/Cargo.toml \
        --target-dir "$microvm_target"
    cp "$microvm_target/release/punk-microvm" "$stage/libexec/punk-microvm"
fi
cp -R tools/new "$stage/share/punk/new"
sh tools/new/ambit-rev.sh "$PWD" > "$stage/share/punk/new/ambit-rev"
test -s "$stage/share/punk/new/ambit-rev" || { echo "package.sh: no ambit rev in platforms/server/host/Cargo.toml"; exit 1; }
cp platforms/server/host/rust-toolchain.toml "$stage/share/punk/new/rust-toolchain.toml"
if command -v sha256sum > /dev/null 2>&1; then
    sha256sum install.sh | awk '{ print $1 }' > "$stage/share/punk/new/install-sha256"
else
    shasum -a 256 install.sh | awk '{ print $1 }' > "$stage/share/punk/new/install-sha256"
fi
cp src/punk/llms.txt "$stage/share/punk/llms.txt"
for d in skills templates; do
    if [ -d "$d" ]; then cp -R "$d" "$stage/share/punk/$d"; fi
done
cp README.md "$stage/README.md"
printf '%s\n' "$version" > "$stage/VERSION"

# The API files of a platform (and the cli platform's prebuilt host), not
# its Rust sources or build output.
copy_api() {
    mkdir -p "$stage/$1"
    for f in "$1"/*.roc "$1"/*.punk "$1"/README.md; do
        if [ -f "$f" ]; then cp "$f" "$stage/$1/"; fi
    done
}
copy_api platforms/cli
cp -R platforms/cli/targets "$stage/platforms/cli/targets"
copy_api platforms/server
copy_api platforms/tui
copy_api platforms/text
cp -R platforms/text/targets "$stage/platforms/text/targets"
mkdir -p "$stage/platforms/text/loader"
cp platforms/text/loader/text.mjs platforms/text/loader/text.cjs "$stage/platforms/text/loader/"
copy_api platforms/browser
cp -R platforms/browser/targets "$stage/platforms/browser/targets"
mkdir -p "$stage/platforms/browser/shim"
cp platforms/browser/shim/browser.mjs platforms/browser/shim/browser.css platforms/browser/shim/start.mjs platforms/browser/shim/index.html "$stage/platforms/browser/shim/"
copy_api packages/json
copy_api packages/markdown

sh tools/release/vendor-hosts.sh "$stage/share/punk/vendor"

tar -C dist -czf "dist/$name.tar.gz" "$name"
rm -rf "$stage"
echo "dist/$name.tar.gz"
