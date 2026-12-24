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

# A module that grows past its limit shows up here, in the PR that grows it
# (#437). The limits are about 1.4 times the size measured when they were set;
# raise one in the same PR when the growth is expected.
check_size() {
    size=$(wc -c < "$1")
    if [ "$size" -gt "$2" ]; then
        echo "$1 is $size bytes, over its limit of $2 (test/text-module.sh)" >&2
        exit 1
    fi
    echo "ok   $1: $size bytes (limit $2)"
}

cd examples/text-module
rm -rf build
"$punk" build
for f in banner.wasm banner.mjs banner.cjs; do test -f "build/$f"; done
node test.mjs
check_size build/banner.wasm 96000
# The same module built for size (`[app] opt = "size"`, #437).
rm -rf build
"$punk" build --opt=size
node test.mjs
check_size build/banner.wasm 200000
if "$punk" build --opt=fast > /dev/null 2>&1; then
    echo "punk build --opt=fast was accepted" >&2
    exit 1
fi

cd "$root/test/text-host"
rm -rf build
"$punk" build
node test.mjs
