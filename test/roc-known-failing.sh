#!/bin/sh
# Roc bugs that punk works around, kept as programs that still crash Roc.
# Each case must still crash: when a Roc sync fixes one, this test fails on
# purpose, so we can drop the workaround and its known-issue note. The
# upstream job runs it with the new Roc before it pins it.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0

# #439: boxy lowering crash on a top-level constant with nested polymorphic
# captures (found in #434).
case_file=test/roc-known-failing/439-boxy-capture.punk
"$punk" check "$case_file" > "$work/out" 2>&1 || true
# The crash must be this one: another crash means #439 changed or is
# hidden behind a new bug, and needs a look.
boxy="Boxy lowering invariant violated: a worker without a type table read an input-dependent recipe"
if grep -qF "$boxy" "$work/out"; then
    :
elif grep -q "internal compiler error" "$work/out"; then
    echo "roc-known-failing.sh: $case_file crashes Roc, but no longer with the #439 message:" >&2
    sed 's/^/  | /' "$work/out" >&2
    failed=1
else
    echo "roc-known-failing.sh: $case_file no longer crashes Roc." >&2
    echo "  Roc fixed #439: remove the known issue from CHANGELOG.md, llms.in.md," >&2
    echo "  skills/punk-text-module and this case." >&2
    sed 's/^/  | /' "$work/out" >&2
    failed=1
fi
# The documented workaround, `entry : {} -> Parser Bool`, must not crash.
sed 's/^entry : Parser Bool/entry : {} -> Parser Bool/; s/^entry =/entry _ =/; s/run entry "x"/run (entry {}) "x"/' "$case_file" > "$work/workaround.punk"
cmp -s "$case_file" "$work/workaround.punk" && { echo "roc-known-failing.sh: could not write the #439 workaround" >&2; exit 1; }
# Its warnings (a match on a constant) don't matter here.
"$punk" check "$work/workaround.punk" > "$work/out" 2>&1 || true
if grep -q "internal compiler error" "$work/out" || ! grep -q " 0 errors" "$work/out"; then
    echo "roc-known-failing.sh: the #439 workaround fails:" >&2
    sed 's/^/  | /' "$work/out" >&2
    failed=1
fi

exit "$failed"
