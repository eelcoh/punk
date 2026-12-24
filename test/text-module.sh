#!/bin/sh
# The text platform end to end (ADR 0007, amendment "a text module
# platform"): builds examples/text-module with `punk build` and calls it from
# Node through the loaders the build writes next to the .wasm
# (examples/text-module/test.mjs), then the host's edge cases in
# test/text-host (an answer that is a slice of the input, a stack overflow).
# Also checks that the CommonJS loader is
# the one cjs.sh makes from the ES module.
#
# Run from the repository root after `zig build` and `sh test/setup.sh`;
# needs node.
set -eu
root=$(pwd)
punk="$root/zig-out/bin/punk"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
cp platforms/text/loader/text.mjs platforms/text/loader/cjs.sh "$tmp/"
(cd "$tmp" && sh cjs.sh)
if ! cmp -s "$tmp/text.cjs" platforms/text/loader/text.cjs; then
    echo "platforms/text/loader/text.cjs is out of date: run 'sh cjs.sh' in platforms/text/loader" >&2
    exit 1
fi
echo "ok   text.cjs is made from text.mjs"

cd examples/text-module
rm -rf build
"$punk" build
for f in banner.wasm banner.mjs banner.cjs; do test -f "build/$f"; done
node test.mjs

cd "$root/test/text-host"
rm -rf build
"$punk" build
node test.mjs
