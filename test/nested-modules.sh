#!/bin/sh
# Modules in folders of an app (#672, ADR 0029): `import Api.Price` is the
# file Api/Price.punk in the folder of the main module, in whichever module
# the import is. Runs every command on test/fixtures/nested-modules, and
# checks that errors in and about such modules name the punk file.
# Run from the repo root after `zig build` and test/setup.sh.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=$work/app
cp -R test/fixtures/nested-modules "$app"
cd "$app"

fail() {
    echo "nested-modules.sh: $*" >&2
    exit 1
}

# passes NAME COMMAND...: the command works, with its output in $work/out.
passes() {
    name=$1
    shift
    timeout 120 "$punk" "$@" > "$work/out" 2>&1 || fail "$name failed: $(cat "$work/out")"
}

# rejects NAME TEXT COMMAND...: the command fails and says TEXT.
rejects() {
    name=$1
    text=$2
    shift 2
    if timeout 120 "$punk" "$@" > "$work/out" 2>&1; then fail "$name passed"; fi
    tr -s ' \n' '  ' < "$work/out" > "$work/line"
    grep -qF "$text" "$work/line" || fail "$name does not say '$text': $(cat "$work/out")"
    if grep -q '\.roc: \|FileNotFound' "$work/out"; then fail "$name shows a Roc file: $(cat "$work/out")"; fi
}

expected='total 13
twice 14
free'

passes "check" check
passes "check of a nested module" check src/Api/V1/Bill.punk
passes "run" run
[ "$(cat "$work/out")" = "$expected" ] || fail "run printed: $(cat "$work/out")"
passes "build" build
[ "$(./build/nested-modules)" = "$expected" ] || fail "the built app printed: $(./build/nested-modules)"
passes "test" test
grep -qF "All (7) tests passed" "$work/out" || fail "test: $(cat "$work/out")"
passes "fmt --check" fmt --check
passes "fix" fix

# One module's tests (and those of the module it imports), from the app, from a folder in it and from elsewhere.
passes "test of a nested module" test src/Api/V1/Bill.punk
grep -qF "All (2) tests passed" "$work/out" || fail "test of a nested module: $(cat "$work/out")"
(cd src/Api && passes "test from the module's folder" test Price.punk)
(cd "$work" && passes "test by absolute path" test "$app/src/Shop/Price.punk")

# A strict module (ADR 0036) can be in a folder: Shared.add is not in one.
"$punk" check --json > "$work/json" 2> /dev/null || fail "check --json failed"
grep -q '"module": "Api.Price", "mode": "strict"' "$work/json" || fail "Api.Price is not strict: $(cat "$work/json")"

# A module that isn't there: from the main module and from a nested one.
cp src/Main.punk "$work/Main.punk"
cp src/Api/V1/Bill.punk "$work/Bill.punk"
cp src/Shop/Price.punk "$work/Price.punk"
sed 's/^import Api.V1.Bill$/import Api.V2.Bill/' "$work/Main.punk" > src/Main.punk
rejects "a missing module" "P701: there is no module Api.V2.Bill: no file Api/V2/Bill.punk in the folder of the program's main module" check
cp "$work/Main.punk" src/Main.punk
sed 's/^import Shared$/import Api.Shared as Shared/' "$work/Bill.punk" > src/Api/V1/Bill.punk
rejects "a missing module in a nested module" "P701: there is no module Api.Shared: no file Api/Shared.punk" check
grep -q 'src/Api/V1/Bill.punk:4' "$work/out" || fail "P701 is not in Bill.punk: $(cat "$work/out")"

# A mistake in a nested module is shown in its own file.
sed 's/shipping = 3/shipping = "3"/' "$work/Bill.punk" > src/Api/V1/Bill.punk
rejects "a type error in a nested module" "src/Api/V1/Bill.punk" check
sed 's/== 13/== 14/' "$work/Bill.punk" > src/Api/V1/Bill.punk
rejects "a failing expect in a nested module" "src/Api/V1/Bill.punk" test
cp "$work/Bill.punk" src/Api/V1/Bill.punk

# `Price` in Shop.Price is the import (#675), also in what an error says.
sed 's/Price.amount price == 0/Price.amount price == "x"/' "$work/Price.punk" > src/Shop/Price.punk
rejects "a type error with the import Price" "src/Shop/Price.punk" check
if grep -q 'Punk__' "$work/out"; then fail "an error shows the import's name in Roc: $(cat "$work/out")"; fi
sed 's/Price.amount price == 0/Price.amounts price == 0/' "$work/Price.punk" > src/Shop/Price.punk
rejects "an unknown name of the import Price" "P702: Price has no amounts" check
cp "$work/Price.punk" src/Shop/Price.punk
passes "check afterwards" check

# The same in a library.
mkdir "$work/library"
cp -R "$app/src" "$work/library/src"
rm "$work/library/src/Main.punk"
cat > "$work/library/punk.toml" <<'EOF'
[package]
name = "prices"
version = "1.0.0"
source-dir = "src"
exposes = ["Shop.Price"]
EOF
cd "$work/library"
passes "the header of a library" check --schema punk.toml
passes "check of a library" check
passes "test of a library's module" test src/Shop/Price.punk

echo "nested-modules.sh: modules in folders check, run, build and test in an app"
