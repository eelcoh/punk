#!/bin/sh
# The two cases of the ADR 0021 amendment (#432): a function passed where
# one of fewer parameters is expected (`List.map add xs`, wrap), and a
# function value called with more arguments than its type's first Roc
# call takes (call in steps). Each program in test/infer/arity/ is one
# that Roc rejects as punk translates it today; with the type checker's
# arity (PUNK_INFER_ARITY=1, the switch that stays off until the
# amendment's conditions hold) it builds and prints its .out file.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "infer-arity.sh: $*" >&2
    exit 1
}

count=0
for program in "$root"/test/infer/arity/*.punk; do
    name=$(basename "$program" .punk)
    cp "$program" "$work/main.punk"
    if (cd "$work" && "$punk" check main.punk > out 2>&1); then
        fail "$name: builds without the types, so it is not a case for them"
    fi
    (cd "$work" && PUNK_INFER_ARITY=1 "$punk" run main.punk > out 2> err) || fail "$name: does not run with the types: $(cat "$work/err")"
    cmp -s "$work/out" "${program%.punk}.out" || fail "$name: printed $(cat "$work/out"), expected $(cat "${program%.punk}.out")"
    count=$((count + 1))
done
echo "infer-arity.sh: $count programs build only with the types, and run"
