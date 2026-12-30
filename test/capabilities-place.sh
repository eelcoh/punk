#!/bin/sh
# Where capabilities.json lives (ADR 0029, #390): `punk check --schema`
# writes .punk/capabilities.json in the project, uses per capability by
# module and no line numbers; `punk check --uses` gives the places. For one
# release the old place next to the app still works with the warning P603;
# both places at once is the error P505.
set -eu
cd "$(dirname "$0")/.."
punk=${PUNK:-zig-out/bin/punk}
case "$punk" in /*) ;; */*) punk=$(pwd)/$punk ;; esac
repo=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "capabilities-place: $*" >&2; exit 1; }

cp -R examples/todos "$work/app"
cd "$work/app"
"$punk" check --schema src/Main.punk > "$work/schema.txt" 2>&1 || { cat "$work/schema.txt" >&2; fail "check --schema failed"; }
grep -q 'capabilities.json is up to date' "$work/schema.txt" || { cat "$work/schema.txt" >&2; fail "the committed .punk/capabilities.json is not up to date"; }
grep -q '"line"' .punk/capabilities.json && fail ".punk/capabilities.json has line numbers"
grep -q '"postgres todos read": \["' .punk/capabilities.json || fail "no uses by module"

# --uses: one line per use, file:line:col.
"$punk" check --uses > "$work/uses.txt" 2>&1 || { cat "$work/uses.txt" >&2; fail "check --uses failed"; }
grep -Eq '^src/[A-Za-z/]+\.punk:[0-9]+:[0-9]+: postgres todos read \(' "$work/uses.txt" || { cat "$work/uses.txt" >&2; fail "check --uses has no place for 'postgres todos read'"; }
"$punk" check --uses --json src/Main.punk > "$work/uses.json" 2>&1 || { cat "$work/uses.json" >&2; fail "check --uses --json failed"; }
python3 -I -c '
import json, sys
uses = json.load(open(sys.argv[1]))
assert uses and all(set(u) == {"capability", "code", "file", "line", "column"} for u in uses), uses
assert any(u["capability"] == "log" for u in uses), uses
' "$work/uses.json" || fail "check --uses --json is not a list of places"

# --uses on a module of the app: the uses of the whole app.
"$punk" check --uses src/Store.punk > "$work/uses-module.txt" 2>&1 || { cat "$work/uses-module.txt" >&2; fail "check --uses on a module failed"; }
cmp -s "$work/uses.txt" "$work/uses-module.txt" || { diff "$work/uses.txt" "$work/uses-module.txt" >&2; fail "check --uses on a module differs from the app's"; }

# The old place only: a warning, and --schema moves the file.
mv .punk/capabilities.json src/capabilities.json
"$punk" check --json src/Main.punk > "$work/old.json" 2>&1 || true
grep -q '"code": "P603"' "$work/old.json" || { cat "$work/old.json" >&2; fail "no P603 warning for the old place"; }
grep -q punk__p603 "$work/old.json" && fail "the compiler's raw warning about punk__p603 reached the user"
grep -q '"errors": 0' "$work/old.json" || { cat "$work/old.json" >&2; fail "the old place is an error"; }

# Both places: an error.
mkdir -p .punk
cp src/capabilities.json .punk/capabilities.json
"$punk" check --json src/Main.punk > "$work/both.json" 2>&1 && fail "check passed with both places"
grep -q '"code": "P505"' "$work/both.json" || { cat "$work/both.json" >&2; fail "no P505 for both places"; }

rm .punk/capabilities.json
"$punk" check --schema src/Main.punk > "$work/move.txt" 2>&1 || { cat "$work/move.txt" >&2; fail "check --schema failed on the old place"; }
[ -f .punk/capabilities.json ] && [ ! -e src/capabilities.json ] || fail "check --schema did not move capabilities.json"
cmp -s .punk/capabilities.json "$repo/examples/todos/.punk/capabilities.json" || fail "the moved file differs from examples/todos"
"$punk" check src/Main.punk > "$work/after.txt" 2>&1 || { cat "$work/after.txt" >&2; fail "check failed after the move"; }
# A host from an earlier `punk new` reads src/capabilities.json in its
# build.rs: --schema keeps the file there, else that host would build with
# no limits and no query IR (fail closed).
cp .punk/host/build.rs "$work/build.rs"
sed 's|manifest.join("../capabilities.json")|source_dir.join("capabilities.json")|' "$work/build.rs" > .punk/host/build.rs
cmp -s "$work/build.rs" .punk/host/build.rs && fail "could not make an old-style build.rs"
"$punk" check --schema src/Main.punk > "$work/old-host.txt" 2>&1 || { cat "$work/old-host.txt" >&2; fail "check --schema failed with an old host"; }
[ -f src/capabilities.json ] && [ ! -e .punk/capabilities.json ] || { cat "$work/old-host.txt" >&2; fail "check --schema moved the file away from an old host"; }
grep -q 'reads capabilities.json from its old place' "$work/old-host.txt" || { cat "$work/old-host.txt" >&2; fail "no note about the old host"; }
cmp -s src/capabilities.json "$repo/examples/todos/.punk/capabilities.json" || fail "the file for the old host differs"
# With the new block back, the next --schema moves it.
cp "$work/build.rs" .punk/host/build.rs
"$punk" check --schema src/Main.punk > "$work/new-host.txt" 2>&1 || { cat "$work/new-host.txt" >&2; fail "check --schema failed"; }
[ -f .punk/capabilities.json ] && [ ! -e src/capabilities.json ] || fail "check --schema did not move the file for the new host"

echo "capabilities-place: ok"
