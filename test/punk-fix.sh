#!/bin/sh
# Imports as in Elm (ADR 0029): an app that calls its imports by their last
# part without `as` gets the warning P602 (through the compiler's warning
# about `punk_p602_import`), and
# `punk fix` turns it back into the app as it is in examples/catalog.
set -eu
cd "$(dirname "$0")/.."
punk=${PUNK:-zig-out/bin/punk}
case "$punk" in /*) ;; */*) punk=$(pwd)/$punk ;; esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R examples/catalog "$work/app"
# The imports without their `as`.
for f in "$work"/app/src/*.punk; do
    sed 's/^\(import Platform\.\([A-Za-z]*\)\) as \2/\1/' "$f" > "$f.tmp"
    mv "$f.tmp" "$f"
done
if diff -r examples/catalog "$work/app" > /dev/null; then
    echo "punk-fix: examples/catalog has no import with 'as' to take away" >&2
    exit 1
fi

cd "$work/app"
"$punk" check --json src/Main.punk > "$work/out.json" 2> "$work/err.txt" || true
if grep -q punk_p602 "$work/out.json" "$work/err.txt"; then
    echo "punk-fix: the compiler's raw warning about punk_p602_import reached the user" >&2
    cat "$work/out.json" >&2
    exit 1
fi
grep -q '"code": "P602"' "$work/out.json" || { echo "punk-fix: no P602 warning" >&2; cat "$work/out.json" "$work/err.txt" >&2; exit 1; }
grep -q '"machineApplicable": true' "$work/out.json" || { echo "punk-fix: the P602 fix is not machine-applicable" >&2; exit 1; }

# A build, as the build.rs of an app from an earlier punk runs it, doesn't
# warn: the compiler's exit code for a warning would fail it.
"$punk" build --output="$work/libapp.a" src/Main.punk > "$work/build.txt" 2>&1 || {
    echo "punk-fix: punk build fails on short import names, which work in this release" >&2
    cat "$work/build.txt" >&2
    exit 1
}
if grep -q P602 "$work/build.txt"; then echo "punk-fix: punk build reports P602" >&2; exit 1; fi

"$punk" fix > "$work/fix.txt" 2>&1 || { cat "$work/fix.txt" >&2; exit 1; }
cd - > /dev/null
if ! diff -ru examples/catalog "$work/app"; then
    echo "punk-fix: punk fix did not give back examples/catalog" >&2
    cat "$work/fix.txt" >&2
    exit 1
fi
cd "$work/app"
"$punk" check src/Main.punk > "$work/check.txt" 2>&1 || { echo "punk-fix: the fixed app doesn't check clean" >&2; cat "$work/check.txt" >&2; exit 1; }
"$punk" fix 2>&1 | grep -q "nothing to fix" || { echo "punk-fix: a second punk fix still found something" >&2; exit 1; }
# A fix outside the directory punk fix runs in is refused, and changes nothing.
mkdir "$work/elsewhere"
sed 's/^import Platform.Element as Element$/import Platform.Element/' src/View.punk > src/View.tmp
mv src/View.tmp src/View.punk
cp src/View.punk "$work/view-before"
cd "$work/elsewhere"
if "$punk" fix ../app/src/Main.punk > "$work/escape.txt" 2>&1; then
    echo "punk-fix: punk fix changed a file outside the directory it runs in" >&2
    cat "$work/escape.txt" >&2
    exit 1
fi
grep -q "outside" "$work/escape.txt" || { cat "$work/escape.txt" >&2; exit 1; }
cmp -s "$work/view-before" "$work/app/src/View.punk" || { echo "punk-fix: a refused fix still changed View.punk" >&2; exit 1; }
echo "ok   punk fix: P602 in examples/catalog, fixed back to the original"
