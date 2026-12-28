#!/bin/sh
# End-to-end checks for ADR 0035 step 2 (#553):
# - error messages in punk's terms (never mentioning isLt, orderRelativeTo, or where)
# - must-fail cases: plain `a` compared, function in equatable, Str as comparable,
#   custom type without compare or with private compare, isEq/toHash (P106)
# - `punk docs` and `punk diff` showing constraints and detecting constraint changes
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "constraints.sh: $*" >&2
    exit 1
}

check_must_fail() {
    name=$1
    want=$2
    dir="$work/$name"
    mkdir -p "$dir/src"
    printf '[app]\nplatform = "cli"\n' > "$dir/punk.toml"
    cat > "$dir/src/Main.punk"
    if (cd "$dir" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err"); then
        fail "$name unexpectedly passed"
    fi
    combined="$work/combined"
    cat "$work/out" "$work/err" > "$combined"
    grep -q "$want" "$combined" || fail "$name missing '$want': $(cat "$combined")"
    for bad in "isLt" "isGt" "isEq" "toHash" "orderRelativeTo" "where clause" "where \["; do
        if grep -q "$bad" "$combined"; then
            # P106 explicitly names 'isEq' or 'toHash' in its own rule message.
            if [ "$name" = "p106_iseq" ] || [ "$name" = "p106_tohash" ]; then
                continue
            fi
            fail "$name leaked Roc term '$bad': $(cat "$combined")"
        fi
    done
}

check_must_fail plain_eq "Change the type variable a to equatable" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


has : a -> List a -> Bool
has x xs =
    List.member x xs


main! _ =
    Stdout.line! "ok"
PUNK

check_must_fail plain_cmp "Change the type variable a to comparable" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


largest : a -> a -> a
largest x y =
    if x > y then
        x

    else
        y


main! _ =
    Stdout.line! "ok"
PUNK

check_must_fail plain_num "Change the type variable a to number" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


add : a -> a -> a
add x y =
    x + y


main! _ =
    Stdout.line! "ok"
PUNK

check_must_fail eq_not_cmp "Change the type variable equatable to comparable" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


lt : equatable -> equatable -> Bool
lt x y =
    x < y


main! _ =
    Stdout.line! "ok"
PUNK

check_must_fail fn_in_equatable "Functions cannot be compared for equality" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


has : equatable -> List equatable -> Bool
has x xs =
    List.member x xs


main! _ =
    _ = has (fn x = x) []
    Stdout.line! "ok"
PUNK

check_must_fail str_as_comparable "Strings are not comparable yet" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


largest : comparable -> comparable -> comparable
largest x y =
    if x > y then
        x

    else
        y


main! _ =
    _ = largest "a" "b"
    Stdout.line! "ok"
PUNK

check_must_fail str_sort "String.compare" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


main! _ =
    _ = List.sort ["b", "a"]
    Stdout.line! "ok"
PUNK

check_must_fail tuple_cmp "Tuples are not comparable yet" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


main! _ =
    _ = (1, 2) < (1, 3)
    Stdout.line! "ok"
PUNK

check_must_fail p106_iseq "P106:" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


isEq a b =
    True


main! _ =
    Stdout.line! "ok"
PUNK

check_must_fail p106_tohash "P106:" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


toHash a h =
    h


main! _ =
    Stdout.line! "ok"
PUNK

# Custom type without compare, and with unexposed compare.
mkdir -p "$work/priv/src"
printf '[app]\nplatform = "cli"\n' > "$work/priv/punk.toml"
cat > "$work/priv/src/Color.punk" <<'PUNK'
module Color exposing (Color, red, blue)


type Color
    = Red
    | Blue


red : Color
red =
    Red


blue : Color
blue =
    Blue


compare : Color -> Color -> Order
compare _ _ =
    EQ
PUNK
cat > "$work/priv/src/Main.punk" <<'PUNK'
module Main exposing (main!)

import Color exposing (Color, blue, red)
import Platform.Stdout as Stdout


main! _ =
    _ = red < blue
    Stdout.line! "ok"
PUNK
if (cd "$work/priv" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err"); then
    fail "private compare unexpectedly passed"
fi
cat "$work/out" "$work/err" > "$work/combined"
grep -q "compare : Color -> Color -> Order" "$work/combined" || fail "private compare error missing hint: $(cat "$work/combined")"
for bad in "isLt" "orderRelativeTo" "where clause" "where \["; do
    if grep -q "$bad" "$work/combined"; then
        fail "private compare leaked Roc term '$bad': $(cat "$work/combined")"
    fi
done

# punk docs and punk diff show constraint names and detect constraint changes.
mkdir -p "$work/pkg_v1/src" "$work/pkg_v2/src"
cat > "$work/pkg_v1/punk.toml" <<'TOML'
[package]
name = "demo"
version = "1.0.0"
exposes = ["Lib"]
source-dir = "src"
TOML
cat > "$work/pkg_v1/src/Lib.punk" <<'PUNK'
module Lib exposing (has, largest)


has : equatable -> List equatable -> Bool
has x xs =
    List.member x xs


largest : comparable -> comparable -> comparable
largest a b =
    if a > b then
        a

    else
        b
PUNK
cp "$work/pkg_v1/punk.toml" "$work/pkg_v2/punk.toml"
cat > "$work/pkg_v2/src/Lib.punk" <<'PUNK'
module Lib exposing (has, largest)


has : comparable -> List comparable -> Bool
has x xs =
    List.member x xs


largest : comparable1 -> comparable1 -> comparable1
largest a b =
    if a > b then
        a

    else
        b
PUNK

"$punk" docs "$work/pkg_v1/punk.toml" > "$work/docs.md"
grep -q "has : equatable -> List equatable -> Bool" "$work/docs.md" || fail "punk docs missing equatable: $(cat "$work/docs.md")"
grep -q "largest : comparable -> comparable -> comparable" "$work/docs.md" || fail "punk docs missing comparable: $(cat "$work/docs.md")"

"$punk" diff "$work/pkg_v1" "$work/pkg_v2" > "$work/diff.txt"
grep -q "MAJOR" "$work/diff.txt" || fail "punk diff did not mark constraint change as MAJOR: $(cat "$work/diff.txt")"
grep -q "equatable -> List equatable -> Bool" "$work/diff.txt" || fail "punk diff missing before constraint: $(cat "$work/diff.txt")"
grep -q "comparable -> List comparable -> Bool" "$work/diff.txt" || fail "punk diff missing after constraint: $(cat "$work/diff.txt")"
if grep -q "largest" "$work/diff.txt"; then
    fail "punk diff falsely flagged alpha-rename comparable -> comparable1: $(cat "$work/diff.txt")"
fi

echo "constraints.sh: all constraint, compare, error-message, docs and diff checks passed"
