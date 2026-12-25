#!/bin/sh
# The with-and-without-types check of the ADR 0021 amendment (#432):
# translates every .punk file of the repository (the goldens, the
# examples, the tests) with the type checker's arity off and on
# (PUNK_INFER_ARITY=1), and requires the Roc it gives, and what
# `punk check --json` says, to be byte for byte the same. Only the
# programs in test/infer/arity/, which Roc rejects without the types,
# may change. So the types change no program that Roc accepts today.
#
# Then the determinism check: with the types on, the checker reads each
# module's definitions in shuffled orders (PUNK_INFER_SHUFFLE=seed), and
# the files in reverse order; every translation must stay the same.
#
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "infer-arity-corpus.sh: $*" >&2
    exit 1
}

git ls-files '*.punk' > "$work/files"
[ -s "$work/files" ] || fail "no .punk files"
sed -n '1!G;h;$p' "$work/files" > "$work/reversed"

# translate <name> <file list> [env...]: every module's Roc (written by
# the compiler for PUNK_DUMP_ROC) and each file's `punk check --json`.
translate() {
    name=$1
    list=$2
    shift 2
    mkdir -p "$work/$name"
    while read -r file; do
        out="$work/$name/$(printf '%s' "$file" | tr / _).json"
        # stderr left out: a compiler crash (test/roc-known-failing/)
        # prints thread ids and addresses there.
        status=0
        env PUNK_DUMP_ROC="$work/$name" "$@" timeout 300 "$punk" check --json "$file" > "$out" 2> /dev/null || status=$?
        echo "exit $status" >> "$out"
    done < "$list"
}

translate off "$work/files"
translate on "$work/files" PUNK_INFER_ARITY=1
translate shuffle1 "$work/reversed" PUNK_INFER_ARITY=1 PUNK_INFER_SHUFFLE=1
translate shuffle2 "$work/files" PUNK_INFER_ARITY=1 PUNK_INFER_SHUFFLE=2

count=$(find "$work/off" -name '*.roc' | wc -l)
[ "$count" -gt 0 ] || fail "the compiler wrote no translations: is PUNK_DUMP_ROC supported?"

# Only test/infer/arity/ may differ without the types.
arity=$(printf '%s' "$root/test/infer/arity/" | tr / _)
arity_json=test_infer_arity_
changed=$(diff -rq "$work/off" "$work/on" | sed -n 's|^Files .*/off/\([^ ]*\) and .*|\1|p' || true)
only=$(diff -rq "$work/off" "$work/on" | grep '^Only in' || true)
[ -z "$only" ] || fail "with the types, a different set of modules was translated:
$only"
for f in $changed; do
    case $f in
        "$arity"*|"$arity_json"*) ;;
        *) fail "the types change $f, which Roc accepts without them:
$(diff "$work/off/$f" "$work/on/$f" | head -20)" ;;
    esac
done
expected=$(ls "$root"/test/infer/arity/*.punk | wc -l)
seen=$(printf '%s\n' $changed | grep -c "^$arity.*\.roc$" || true)
[ "$seen" -eq "$expected" ] || fail "the types changed $seen of the $expected programs in test/infer/arity/, which need them"

for run in shuffle1 shuffle2; do
    diff -r "$work/on" "$work/$run" > "$work/$run.diff" || fail "the arity depends on the order of the definitions ($run):
$(head -30 "$work/$run.diff")"
done

echo "infer-arity-corpus.sh: $count modules translate the same with and without the types (except the $expected in test/infer/arity/), and in shuffled orders"
