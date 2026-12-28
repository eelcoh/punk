#!/bin/sh
# Workspaces step 1 (ADR 0032, #556): discovery, local packages in libs/,
# member check/test, unexposed module rejection (P703), and negative checks
# for P801-P805 with expected codes and locations.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "workspace.sh: $*" >&2
    exit 1
}

expect_err() {
    label=$1
    dir=$2
    file=$3
    code=$4
    needle=$5
    file_needle=${6:-}
    if (cd "$dir" && "$punk" check --json "$file" > "$work/json" 2> "$work/err"); then
        fail "$label: expected $code failure, but passed: $(cat "$work/json" "$work/err")"
    fi
    combined=$(cat "$work/json" "$work/err")
    printf '%s' "$combined" | grep -qF "$code" || fail "$label: expected $code in output, got: $combined"
    printf '%s' "$combined" | grep -qF "$needle" || fail "$label: expected '$needle' in output, got: $combined"
    if [ -n "$file_needle" ]; then
        printf '%s' "$combined" | grep -qF "$file_needle" || fail "$label: expected file '$file_needle' in output, got: $combined"
    fi
}

make_fixture() {
    ws=$1
    mkdir -p "$ws/apps/server/src" "$ws/apps/browser/src" "$ws/libs/contract/src"
    cat > "$ws/punk.toml" <<'EOF'
[workspace]
punk = "dev"
members = ["apps/server", "apps/browser"]
EOF
    cat > "$ws/libs/contract/punk.toml" <<'EOF'
[package]
source-dir = "src"
exposes = ["Prediction"]

[packages]
Json = "json"
EOF
    cat > "$ws/libs/contract/src/Prediction.punk" <<'EOF'
module Prediction exposing (Prediction, encode, decode)

import Json.Decode as Decode
import Json.Encode as Encode


type alias Prediction =
    { matchId : Int
    , home : Int
    , away : Int
    }


encode : Prediction -> Str
encode p =
    Encode.object
        [ ( "matchId", Encode.int p.matchId )
        , ( "home", Encode.int p.home )
        , ( "away", Encode.int p.away )
        ]
        |> Encode.encode 0


decode : Str -> Result Prediction Str
decode text =
    Decode.decodeString
        (Decode.map3
            (fn m h a = { matchId = m, home = h, away = a })
            (Decode.field "matchId" Decode.int)
            (Decode.field "home" Decode.int)
            (Decode.field "away" Decode.int)
        )
        text
        |> Result.mapError Decode.errorToString


expect
    sample =
        { matchId = 7, home = 2, away = 1 }
    decode (encode sample) == Ok sample


expect
    fixture =
        """{"matchId":3,"home":1,"away":0}"""
    decode fixture == Ok { matchId = 3, home = 1, away = 0 }
EOF
    cat > "$ws/libs/contract/src/Internal.punk" <<'EOF'
module Internal exposing (secret)


secret : Str
secret =
    "private"
EOF
    cat > "$ws/apps/server/punk.toml" <<'EOF'
[app]
platform = "server"

[packages]
Contract = "contract"
EOF
    cat > "$ws/apps/server/src/Main.punk" <<'EOF'
module Main exposing (Settings, main)

import Contract.Prediction as Prediction
import Platform.Config as Config
import Platform.Http as Http


type alias Settings =
    {}


main =
    { settings = Config.succeed {}, handle! = handle! }


handle! : Settings -> Http.Request => Http.Response
handle! _ _ =
    Http.json 200 (Prediction.encode { matchId = 1, home = 2, away = 0 })


expect
    Prediction.decode """{"matchId":1,"home":2,"away":0}""" == Ok { matchId = 1, home = 2, away = 0 }
EOF
    cat > "$ws/apps/browser/punk.toml" <<'EOF'
[app]
platform = "browser"

[packages]
Contract = "contract"
EOF
    cat > "$ws/apps/browser/src/Main.punk" <<'EOF'
module Main exposing (main)

import Contract.Prediction as Prediction
import Platform.Cmd as Cmd
import Platform.Element as Element
import Platform.Sub as Sub


type alias Model =
    { summary : Str }


type Msg
    = NoOp


main =
    { init = init, update = update, view = view, subscriptions = subscriptions }


init : ( Model, Cmd.Cmd Msg )
init =
    ( { summary = Prediction.encode { matchId = 1, home = 2, away = 0 } }, Cmd.none )


update : Msg -> Model -> ( Model, Cmd.Cmd Msg )
update _ model =
    ( model, Cmd.none )


view : Model -> Element.Element Msg
view model =
    Element.text model.summary


subscriptions : Model -> Sub.Sub Msg
subscriptions _ =
    Sub.none


expect
    Prediction.decode """{"matchId":1,"home":2,"away":0}""" == Ok { matchId = 1, home = 2, away = 0 }
EOF
}

# 1. Valid fixture workspace: check and test from inside each member.
ws="$work/ok"
make_fixture "$ws"
(cd "$ws/libs/contract" && "$punk" check src/Prediction.punk > "$work/out" 2> "$work/err") || fail "libs/contract check failed: $(cat "$work/out" "$work/err")"
(cd "$ws/libs/contract" && "$punk" test > "$work/out" 2> "$work/err") || fail "libs/contract test failed: $(cat "$work/out" "$work/err")"
(cd "$ws/apps/browser" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err") || fail "apps/browser check failed: $(cat "$work/out" "$work/err")"
(cd "$ws/apps/browser" && "$punk" test > "$work/out" 2> "$work/err") || fail "apps/browser test failed: $(cat "$work/out" "$work/err")"
(cd "$ws/apps/server" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err") || fail "apps/server check failed: $(cat "$work/out" "$work/err")"
(cd "$ws/apps/server" && "$punk" test src/Main.punk > "$work/out" 2> "$work/err") || fail "apps/server test failed: $(cat "$work/out" "$work/err")"

# 2. Unexposed module crossing a member boundary fails with P703.
ws="$work/unexposed"
make_fixture "$ws"
sed 's/import Contract.Prediction as Prediction/import Contract.Internal as Internal/' "$ws/apps/browser/src/Main.punk" > "$work/Main.punk"
cp "$work/Main.punk" "$ws/apps/browser/src/Main.punk"
expect_err "unexposed module" "$ws/apps/browser" src/Main.punk "P703" "does not expose 'Internal'"

# 3. Bundled name collision (libs/json) fails with P801 at root manifest.
ws="$work/collision"
make_fixture "$ws"
mkdir -p "$ws/libs/json/src"
printf '[package]\nexposes = ["Json"]\n' > "$ws/libs/json/punk.toml"
expect_err "bundled collision" "$ws/apps/browser" src/Main.punk "P801" "collides with bundled package" "punk.toml"

# 4. Duplicate member via symlink fails with P801.
ws="$work/dup"
make_fixture "$ws"
ln -s "$ws/apps/browser" "$ws/apps/browser-link"
printf '[workspace]\npunk = "dev"\nmembers = ["apps/server", "apps/browser", "apps/browser-link"]\n' > "$ws/punk.toml"
expect_err "duplicate symlink member" "$ws/apps/browser" src/Main.punk "P801" "duplicate member" "punk.toml"

# 5. Escaping member via symlink fails with P801.
ws="$work/esc"
make_fixture "$ws"
mkdir -p "$work/outside-member"
printf '[app]\nplatform = "cli"\n' > "$work/outside-member/punk.toml"
ln -s "$work/outside-member" "$ws/apps/esc"
printf '[workspace]\npunk = "dev"\nmembers = ["apps/server", "apps/browser", "apps/esc"]\n' > "$ws/punk.toml"
expect_err "escaping symlink member" "$ws/apps/browser" src/Main.punk "P801" "escapes the workspace root" "punk.toml"

# 6. Compiler mismatch against [workspace].punk fails with P802.
ws="$work/pin-mismatch"
make_fixture "$ws"
printf '[workspace]\npunk = "v9.9.9"\nmembers = ["apps/server", "apps/browser"]\n' > "$ws/punk.toml"
expect_err "pin mismatch" "$ws/apps/browser" src/Main.punk "P802" "v9.9.9" "punk.toml"

# 7. Member overriding pin fails with P802.
ws="$work/pin-override"
make_fixture "$ws"
printf '[app]\nplatform = "browser"\npunk = "dev"\n\n[packages]\nContract = "contract"\n' > "$ws/apps/browser/punk.toml"
expect_err "member pin override" "$ws/apps/browser" src/Main.punk "P802" "override" "punk.toml"

# 8. Unknown bare package name fails with P803 and close-name hint.
ws="$work/unknown-pkg"
make_fixture "$ws"
printf '[app]\nplatform = "browser"\n\n[packages]\nContract = "contrac"\n' > "$ws/apps/browser/punk.toml"
expect_err "unknown bare package" "$ws/apps/browser" src/Main.punk "P803" 'Did you mean' "punk.toml"

# 9. Dependency cycle fails with P804.
ws="$work/cycle"
make_fixture "$ws"
mkdir -p "$ws/libs/a" "$ws/libs/b"
printf '[package]\nexposes = ["A"]\n\n[packages]\nB = "b"\n' > "$ws/libs/a/punk.toml"
printf '[package]\nexposes = ["B"]\n\n[packages]\nA = "a"\n' > "$ws/libs/b/punk.toml"
expect_err "cycle" "$ws/apps/browser" src/Main.punk "P804" "libs/a -> libs/b -> libs/a" "punk.toml"

# 10. Library importing Platform fails with P805 (including odd whitespace and
#     block comments before an app header).
ws="$work/lib-platform"
make_fixture "$ws"
printf 'module Bad exposing (x)\nimport Platform.Clock\nx = 1\n' > "$ws/libs/contract/src/Bad.punk"
expect_err "lib platform import" "$ws/apps/browser" src/Main.punk "P805" "cannot import from Platform" "Bad.punk"
printf 'module Bad exposing (x)\nimport  Platform.Db\nx = 1\n' > "$ws/libs/contract/src/Bad.punk"
expect_err "lib platform double-space import" "$ws/apps/browser" src/Main.punk "P805" "cannot import from Platform" "Bad.punk"
printf 'module Bad exposing (x)\nimport\n    Platform.Db\nx = 1\n' > "$ws/libs/contract/src/Bad.punk"
expect_err "lib platform multiline import" "$ws/apps/browser" src/Main.punk "P805" "cannot import from Platform" "Bad.punk"
printf '{- header comment -}\napp [main!] { Platform: platform "cli" }\n' > "$ws/libs/contract/src/Bad.punk"
expect_err "lib app header after block comment" "$ws/apps/browser" src/Main.punk "P805" "app entry point" "Bad.punk"
printf 'module Bad exposing (doc)\n{-|\nimport Platform.Clock\napp [main!] { Platform: platform "cli" }\n-}\ndoc : Str\ndoc =\n    """\nimport Platform.Db\n"""\n' > "$ws/libs/contract/src/Bad.punk"
(cd "$ws/apps/browser" && "$punk" check src/Main.punk > "$work/out" 2> "$work/err") || fail "comment/string mentioning Platform falsely failed: $(cat "$work/out" "$work/err")"

# 11. Standalone project depending on workspace member by path fails with P803.
ws="$work/standalone-src"
make_fixture "$ws"
mkdir -p "$work/solo/src"
cat > "$work/solo/punk.toml" <<EOF
[app]
platform = "cli"

[packages]
Contract = "../standalone-src/libs/contract"
EOF
cat > "$work/solo/src/Main.punk" <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout


main! : () -> Result () Str
main! _ =
    Stdout.line! "hi"
EOF
expect_err "standalone to workspace edge" "$work/solo" src/Main.punk "P803" "standalone project cannot depend on a workspace member" "punk.toml"

echo "workspace.sh: ok"
