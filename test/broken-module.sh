#!/bin/sh
# A module that can't be read (#612): `punk check` and `punk check --schema`
# report the error in that module and say nothing about the tables it seems
# to have lost, and `punk fmt` reports the error too.
set -eu
cd "$(dirname "$0")/.."
punk=${PUNK:-zig-out/bin/punk}
case "$punk" in /*) ;; */*) punk=$(pwd)/$punk ;; esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "broken-module: $*" >&2; cat "$work/out.txt" >&2; exit 1; }

# An app with a table in Store and one in Logins. Titles imports Store.
cp -R examples/todos "$work/app"
cd "$work/app"
cat > src/Logins.punk <<'PUNK'
module Logins exposing (Login, logins)


type alias Login =
    { id : Str
    , at : Int
    }


table logins : Login
    key id
    read nobody
    insert nobody
    update nobody
    delete nobody
PUNK
cat > src/Titles.punk <<'PUNK'
module Titles exposing (count)

import Store


count : List Str -> Int
count titles =
    case titles of
        [_, ..rest] ->
            1 + count rest

        _ ->
            0
PUNK
sed 's/^import Store exposing.*/&\nimport Logins\nimport Titles/' src/Main.punk > "$work/Main.punk"
cp "$work/Main.punk" src/Main.punk
"$punk" check --schema src/Main.punk > "$work/out.txt" 2>&1 || fail "check --schema failed on the whole app"
grep -q 'CREATE TABLE logins' src/schema.sql || fail "schema.sql has no logins"
cp src/schema.sql "$work/schema.sql"
cp .punk/capabilities.json "$work/capabilities.json"

# One module broken at a time: the one with the table, the one that imports it.
for module in Titles Store; do
    cp "src/$module.punk" "$work/whole.punk"
    printf '\n\nbroken names =\n    case names of\n        [_, .._] ->\n            1\n' >> "src/$module.punk"
    line=$(grep -n '\.\._' "src/$module.punk" | cut -d: -f1)

    for args in "check src/Main.punk" "check --schema src/Main.punk" "check src/Titles.punk" "fmt src/$module.punk"; do
        # shellcheck disable=SC2086
        if "$punk" $args > "$work/out.txt" 2>&1; then fail "punk $args: no error, with $module broken"; fi
        grep -q "src/$module.punk:$line:15" "$work/out.txt" || fail "punk $args: doesn't say where $module is broken"
        grep -q "expected ']' or ',' but found '_'" "$work/out.txt" || fail "punk $args: doesn't say what is wrong in $module"
        if grep -q 'P405\|gone' "$work/out.txt"; then fail "punk $args: concludes something about the tables, with $module broken"; fi
    done
    cmp -s "$work/schema.sql" src/schema.sql || fail "schema.sql changed, with $module broken"
    cmp -s "$work/capabilities.json" .punk/capabilities.json || fail "capabilities.json changed, with $module broken"
    cp "$work/whole.punk" "src/$module.punk"
done

# The table really gone: P405 as before.
sed '/^import Logins/d' "$work/Main.punk" > src/Main.punk
if "$punk" check src/Main.punk > "$work/out.txt" 2>&1; then fail "a table that is gone gives no error"; fi
grep -q "P405: the table 'logins'" "$work/out.txt" || fail "a table that is gone gives no P405"
