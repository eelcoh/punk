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

# still_crashes ISSUE FILE MESSAGE PLACES: FILE crashes Roc with MESSAGE.
# Another crash means the bug changed or is hidden behind a new one, and
# needs a look. PLACES is where punk speaks of it.
# `--specialize=no` is what `punk check` does by itself; written out, punk
# shows the crash and doesn't look for the answer another way (#615).
still_crashes() {
    "$punk" check --specialize=no "$2" > "$work/out" 2>&1 || true
    if grep -qF "$3" "$work/out"; then
        return
    elif grep -q "internal compiler error" "$work/out"; then
        echo "roc-known-failing.sh: $2 crashes Roc, but no longer with the $1 message:" >&2
    else
        echo "roc-known-failing.sh: $2 no longer crashes Roc." >&2
        echo "  Roc fixed $1: remove the known issue from $4" >&2
        echo "  and this case." >&2
    fi
    sed 's/^/  | /' "$work/out" >&2
    failed=1
}

# works_around ISSUE FILE: the documented workaround, in FILE, must not crash.
# Its warnings (a match on a constant) don't matter here.
works_around() {
    "$punk" check --specialize=no "$2" > "$work/out" 2>&1 || true
    if ! grep -q "internal compiler error" "$work/out" && grep -q " 0 errors\|No errors" "$work/out"; then return; fi
    echo "roc-known-failing.sh: the $1 workaround fails:" >&2
    sed 's/^/  | /' "$work/out" >&2
    failed=1
}

# #439: boxy lowering crash on a top-level constant with nested polymorphic
# captures (found in #434).
case_file=test/roc-known-failing/439-boxy-capture.punk
still_crashes "#439" "$case_file" \
    "Boxy lowering invariant violated: a worker without a type table read an input-dependent recipe" \
    "CHANGELOG.md, llms.in.md, skills/punk-text-module"
# `entry : {} -> Parser Bool`
sed 's/^entry : Parser Bool/entry : {} -> Parser Bool/; s/^entry =/entry _ =/; s/run entry "x"/run (entry {}) "x"/' "$case_file" > "$work/workaround.punk"
cmp -s "$case_file" "$work/workaround.punk" && { echo "roc-known-failing.sh: could not write the #439 workaround" >&2; exit 1; }
works_around "#439" "$work/workaround.punk"

# #615: boxy lowering crash on a constant with a type variable that a function
# of another module uses.
case_dir=test/roc-known-failing/615-boxy-literal
still_crashes "#615" "$case_dir/Main.punk" \
    "Boxy lowering invariant violated: an edge's 0 literal arguments do not cover its callee's 1 literal requirements" \
    "CHANGELOG.md, llms.in.md"
# `plain : {} -> Attribute msg`
cp -R "$case_dir" "$work/615"
sed 's/^plain : /plain : {} -> /; s/^plain =/plain _ =/' "$case_dir/Look.punk" > "$work/615/Look.punk"
sed 's/Look\.plain/Look.plain {}/g' "$case_dir/Pad.punk" > "$work/615/Pad.punk"
for file in Look Pad; do
    cmp -s "$case_dir/$file.punk" "$work/615/$file.punk" && { echo "roc-known-failing.sh: could not write the #615 workaround" >&2; exit 1; }
done
works_around "#615" "$work/615/Main.punk"

exit "$failed"
