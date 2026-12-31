#!/bin/sh
# What punk says about code that takes a `Result` where there is a `Maybe`
# (ADR 0037): `try` on any `Maybe`, in punk's words and not Roc's, and the
# lookups that returned a `Result` before v0.1.13 (P604). examples/maybe.punk
# has the tests of the functions themselves.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "maybe.sh: $*" >&2
    exit 1
}

# check_fails <name> <text>...: the program on stdin fails with each text.
check_fails() {
    name=$1
    shift
    cat > "$work/$name.punk"
    if "$punk" check "$work/$name.punk" > "$work/out" 2>&1; then
        fail "$name passed punk check"
    fi
    # Without the line breaks of the terminal's width.
    tr -s '\n ' '  ' < "$work/out" > "$work/line"
    for want in "$@"; do
        grep -qF "$want" "$work/line" || fail "$name doesn't say '$want': $(cat "$work/out")"
    done
    for bad in "? operator" "Try type" "Just("; do
        if grep -qF "$bad" "$work/line"; then fail "$name says '$bad': $(cat "$work/out")"; fi
    done
}

# The type checker finds this one: the Maybe has a name first.
check_fails Named "try takes a Result, but this is a Maybe" "Result.fromMaybe" "x = try found" "Named.punk:9:13" <<'PUNK'
module Named exposing (firstOf)


firstOf : List Int -> Result Int _
firstOf xs =
    found =
        List.head xs

    x = try found

    Ok x
PUNK

# A function of the program that returns one, too.
check_fails Own "try takes a Result, but this is a Maybe" "Result.fromMaybe" <<'PUNK'
module Own exposing (double)


half : Int -> Maybe Int
half n =
    if n % 2 == 0 then
        Just (n // 2)

    else
        Nothing


double : Int -> Result Int _
double n =
    x = try half n

    Ok x
PUNK

# A type error that is not about a Maybe stays as it was.
cat > "$work/Other.punk" <<'PUNK'
module Other exposing (f)


f : Int -> Result Int _
f n =
    x = try (n + 1)

    Ok x
PUNK
if "$punk" check "$work/Other.punk" > "$work/out" 2>&1; then fail "Other passed punk check"; fi
if grep -q "fromMaybe" "$work/out"; then fail "Other is about a Maybe: $(cat "$work/out")"; fi

# All the old uses of a lookup in one go, each at its own place.
check_fails Old \
    "'List.get' returns a 'Maybe' since v0.1.13: use 'Just' and 'Nothing'" \
    "'Dict.get' returns a 'Maybe' since v0.1.13" \
    "'U64.fromStr' returns a 'Maybe' since v0.1.13, and 'try' takes a 'Result'" \
    "There are 3 errors" <<'PUNK'
module Old exposing (atZero, priceOf, parse)


atZero : List Int -> Int
atZero xs =
    case List.get 0 xs of
        Ok x ->
            x

        Err _ ->
            0


priceOf : Str -> Dict Str Int -> Int
priceOf name prices =
    prices |> Dict.get name |> Result.withDefault 0


parse : Str -> Result U64 _
parse text =
    Ok (try U64.fromStr text)
PUNK

# `punk check --json` has the same rule, and `punk fix --check` counts it as
# code of an older release.
"$punk" check --json "$work/Old.punk" > "$work/old.json" 2>/dev/null || true
[ "$(grep -c '"code": "P604"' "$work/old.json")" = 3 ] || fail "not three P604 in the JSON: $(cat "$work/old.json")"

mkdir -p "$work/app/src"
printf '[app]\nplatform = "cli"\n' > "$work/app/punk.toml"
cat > "$work/app/src/Main.punk" <<'PUNK'
module Main exposing (main!)

import Platform.Stdout as Stdout


main! : List Str => {}
main! args =
    Stdout.line! (args |> List.first |> Result.withDefault "world")
PUNK
if (cd "$work/app" && "$punk" fix --check) > "$work/out" 2>&1; then fail "punk fix --check passed old code"; fi
grep -q "P604" "$work/out" || fail "punk fix --check doesn't name P604: $(cat "$work/out")"

echo "maybe.sh: Maybe where a Result is needed is explained"
