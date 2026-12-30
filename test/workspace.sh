#!/bin/sh
# Workspaces (ADR 0032). Step 1 (#556): discovery, local packages in libs/,
# member check/test, unexposed module rejection (P703), and negative checks
# for P801-P805 with expected codes and locations. Step 2 (#557): the commands
# at the root and in a member, and the record of local packages (P806).
# `punk new workspace` itself is in test/new-workspace.sh.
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
    # The root says the same. (The compiler's report wraps its lines.)
    case "$dir" in
        */apps/browser)
            if (cd "$dir/../.." && "$punk" check > "$work/out" 2>&1); then fail "$label: punk check at the root passed"; fi
            tr -s ' \n' ' ' < "$work/out" > "$work/flat"
            for text in "$code" "$needle"; do
                grep -qF "$text" "$work/flat" || fail "$label: expected '$text' at the root, got: $(cat "$work/out")"
            done ;;
    esac
}

# Runs `punk ARGS` in the folder $1, with both outputs in $work/out.
ok() {
    dir=$1
    shift
    (cd "$dir" && "$punk" "$@" > "$work/out" 2>&1) || fail "punk $* in $dir failed: $(cat "$work/out")"
}

not_ok() {
    dir=$1
    shift
    if (cd "$dir" && "$punk" "$@" > "$work/out" 2>&1); then fail "punk $* in $dir passed: $(cat "$work/out")"; fi
}

says() {
    grep -qF -- "$1" "$work/out" || fail "expected '$1', got: $(cat "$work/out")"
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

# 12. The commands at the root: every member, the libraries first, and each
#     diagnostic with its member. The server has no host here, so what needs
#     one (its simulations, its program) is in test/new-workspace.sh.
ws="$work/root"
make_fixture "$ws"
mkdir -p "$ws/apps/tool/src" "$ws/libs/scoring" "$ws/infra" "$ws/apps/stray/src"
cat > "$ws/punk.toml" <<'EOF'
[workspace]
punk = "dev"
members = ["apps/tool", "apps/server", "apps/browser"]
EOF
printf '[app]\nplatform = "cli"\n\n[packages]\nScoring = "scoring"\n' > "$ws/apps/tool/punk.toml"
cat > "$ws/apps/tool/src/Main.punk" <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Scoring.Points as Points


main! : List Str => {}
main! _ =
    Stdout.line! (String.fromInt (Points.points 2))


expect Points.points 1 == 3
EOF
printf '[package]\nexposes = ["Points", "Rules"]\n' > "$ws/libs/scoring/punk.toml"
cat > "$ws/libs/scoring/Rules.punk" <<'EOF'
module Rules exposing (exact)


exact : Int
exact =
    3


expect exact == 3
EOF
cat > "$ws/libs/scoring/Points.punk" <<'EOF'
module Points exposing (points)

import Rules


points : Int -> Int
points n =
    n * Rules.exact


expect points 2 == 6
EOF
# Nothing reads these: not a member, not a source.
mkdir -p "$ws/apps/tool/build" "$ws/apps/tool/src/migrations"
for file in infra/Broken.punk apps/stray/src/Main.punk apps/tool/build/Made.punk apps/tool/src/migrations/0001.punk; do
    printf 'not  punk\n' > "$ws/$file"
done

ok "$ws" fmt
ok "$ws" fmt --check
not_ok "$ws" check
says "apps/server/.punk/capabilities.json:1:1: P806: the record of what apps/server uses is missing"
says "punk check failed in apps/server"
ok "$ws" check --schema
ok "$ws" check
[ "$(grep '^── ' "$work/out" | tr '\n' ' ')" = "── libs/scoring ── apps/tool ── libs/contract ── apps/server ── apps/browser " ] || fail "wrong order: $(cat "$work/out")"
ok "$ws" fix
ok "$ws" fix --check

# Every expect of a library runs once, also of the module that another imports.
ok "$ws/libs/scoring" test
says "All (2) tests passed"
ok "$ws/libs/scoring" check
ok "$ws/libs/scoring" build
says "there is no program to build"
ok "$ws/libs/scoring" check --schema
ok "$ws/libs/scoring" check --schema punk.toml
says "it has nothing to write"
test ! -e "$ws/libs/scoring/main.roc" || fail "check --schema wrote the header of a workspace library"
ok "$ws/apps/tool" check
# In an app only its own: those of the libraries are run by the libraries
# (#580). The same with a file, and with the program's own modules.
ok "$ws/apps/tool" test
says "All (1) tests passed"
ok "$ws" test apps/tool/src/Main.punk
says "All (1) tests passed"
cp "$ws/apps/tool/src/Main.punk" "$work/Tool.punk"
printf 'module Own exposing (two)\n\n\ntwo : Int\ntwo =\n    2\n\n\nexpect two == 2\n' > "$ws/apps/tool/src/Own.punk"
sed 's/^import Scoring.Points as Points$/import Own\n&/; s/points 2)/points Own.two)/' "$work/Tool.punk" > "$ws/apps/tool/src/Main.punk"
ok "$ws/apps/tool" test
says "All (2) tests passed"
cp "$work/Tool.punk" "$ws/apps/tool/src/Main.punk"
rm "$ws/apps/tool/src/Own.punk"
ok "$ws/apps/tool" build
[ "$("$ws/apps/tool/build/tool")" = 6 ] || fail "the built tool doesn't say 6"
not_ok "$ws" run
says "cd apps/tool && punk run"
not_ok "$ws/libs/scoring" run
says "libs/scoring is a library"
not_ok "$ws" check --json
says "in the member's folder"

# Without a file outside a workspace too.
printf '[app]\nplatform = "cli"\n' > "$work/solo/punk.toml"
sed 's/^main! : .*/main! : List Str => {}/' "$work/solo/src/Main.punk" > "$work/Main.punk"
cp "$work/Main.punk" "$work/solo/src/Main.punk"
ok "$work/solo" fmt
ok "$work/solo" fmt --check
ok "$work/solo" check
ok "$work/solo" check --json
says '"errors": 0'

# 13. The record: the library's member path and the hash of ADR 0032, computed
#     here on its own.
record="$ws/apps/server/.punk/capabilities.json"
library_hash() {
    python3 - "$1" <<'EOF'
import hashlib, os, sys

root = os.fsencode(sys.argv[1])
files = [os.path.relpath(os.path.join(d, f), root) for d, _, names in os.walk(root) for f in names]
digest = hashlib.sha256()
for path in sorted(f for f in files if f == b"punk.toml" or f.endswith(b".punk")):
    with open(os.path.join(root, path), "rb") as source:
        body = source.read()
    for part in (path, body):
        digest.update(len(part).to_bytes(8, "big") + part)
print(digest.hexdigest())
EOF
}
hash=$(library_hash "$ws/libs/contract")
grep -qF "\"Contract\": { \"path\": \"libs/contract\", \"sha256\": \"$hash\" }" "$record" || fail "no path and hash ($hash) of the contract: $(cat "$record")"

# A change in the library makes the record stale, for check and build, at the
# root and in the server; a file that is no source doesn't.
printf 'notes\n' > "$ws/libs/contract/notes.txt"
ok "$ws" check
printf '\n\n-- changed\n' >> "$ws/libs/contract/src/Internal.punk"
for dir in "$ws" "$ws/apps/server"; do
    for command in check build; do
        not_ok "$dir" "$command"
        says "P806: the record of what apps/server uses is from before a change in libs/contract"
    done
done
ok "$ws/apps/browser" check
ok "$ws/apps/server" check --schema
ok "$ws" check
grep -qF "$(library_hash "$ws/libs/contract")" "$record" || fail "check --schema kept the old hash"

# A library behind a library is in the record too, by its path.
printf '[app]\nplatform = "server"\n\n[packages]\nScoring = "scoring"\nContract = "contract"\n' > "$ws/apps/server/punk.toml"
printf '[package]\nexposes = ["Points", "Rules"]\n\n[packages]\nBase = "base"\n' > "$ws/libs/scoring/punk.toml"
mkdir "$ws/libs/base"
printf '[package]\nexposes = ["Base"]\n' > "$ws/libs/base/punk.toml"
printf 'module Base exposing (one)\n\n\none : Int\none =\n    1\n' > "$ws/libs/base/Base.punk"
ok "$ws/apps/server" check --schema
grep -qF "\"libs/base\": { \"path\": \"libs/base\", \"sha256\": \"$(library_hash "$ws/libs/base")\" }" "$record" || fail "the record misses libs/base: $(cat "$record")"

# 14. A library that doesn't compile: its error once, with its path; the apps
#     that use it are skipped and the others are checked.
cp "$ws/libs/scoring/Rules.punk" "$work/Rules.punk"
sed 's/^    3$/    "three"/' "$work/Rules.punk" > "$ws/libs/scoring/Rules.punk"
not_ok "$ws" check
says "libs/scoring/Rules.punk"
says "skipped: libs/scoring, which it uses, has errors"
says "for apps/browser/src/Main.punk"
says "punk check failed in libs/scoring; skipped apps/tool, apps/server"
cp "$work/Rules.punk" "$ws/libs/scoring/Rules.punk"

# A failing test names its member, and the other members still run.
sed 's/== 3$/== 4/' "$ws/apps/tool/src/Main.punk" > "$work/Main.punk"
cp "$work/Main.punk" "$ws/apps/tool/src/Main.punk"
not_ok "$ws" test
says "apps/tool/src/Main.punk"
says "── apps/browser"

# At the root each expect of a library runs once: a failure is reported by the
# library, and not again by the app that uses it.
cp "$work/Tool.punk" "$ws/apps/tool/src/Main.punk"
sed 's/== 6$/== 7/' "$ws/libs/scoring/Points.punk" > "$work/Points.punk"
cp "$work/Points.punk" "$ws/libs/scoring/Points.punk"
not_ok "$ws" test
[ "$(grep -c '^expect points.*== 7' "$work/out")" = 1 ] || fail "the library's failure is not reported once: $(cat "$work/out")"
[ "$(sed -n '/^── apps\/tool$/,/^── /p' "$work/out" | grep -c 'All (1) tests passed')" = 1 ] || fail "apps/tool ran other tests than its own: $(cat "$work/out")"
says "punk test failed in libs/scoring, apps/server"

# 15. `punk fix` in an app leaves its library alone; at the root both change.
ws="$work/fix"
make_fixture "$ws"
for file in libs/contract/src/Prediction.punk apps/browser/src/Main.punk; do
    sed 's/^import Json.Decode as Decode$/import Json.Decode/; s/^import Platform.Element as Element$/import Platform.Element/' "$ws/$file" > "$work/Main.punk"
    cp "$work/Main.punk" "$ws/$file"
done
not_ok "$ws" fix --check
says "punk fix failed in libs/contract, apps/browser"
(cd "$ws/apps/browser" && "$punk" fix > "$work/out" 2>&1) || fail "punk fix in the app failed: $(cat "$work/out")"
grep -q '^import Json.Decode$' "$ws/libs/contract/src/Prediction.punk" || fail "punk fix in the app changed the library"
ok "$ws" fix
grep -q '^import Json.Decode as Decode$' "$ws/libs/contract/src/Prediction.punk" || fail "punk fix at the root left the library"
grep -q '^import Platform.Element as Element$' "$ws/apps/browser/src/Main.punk" || fail "punk fix left the app"
ok "$ws" fix --check

# 16. Bundled markdown package in a workspace (#617): works in a member,
#     P801 refuses libs/markdown, and P803 names every bundled package.
ws="$work/markdown"
mkdir -p "$ws/apps/blog/src"
cat > "$ws/punk.toml" <<'EOF'
[workspace]
punk = "dev"
members = ["apps/blog"]
EOF
cat > "$ws/apps/blog/punk.toml" <<'EOF'
[app]
name = "blog"
platform = "browser"

[packages]
Markdown = "markdown"
EOF
cat > "$ws/apps/blog/src/Main.punk" <<'EOF'
module Main exposing (Model, Msg, main)

import Markdown.Block as Block
import Platform.Cmd as Cmd
import Platform.Element as Element exposing [Element]
import Platform.Sub as Sub


type alias Model =
    List Block.Block


type Msg
    = NoOp


main =
    { init = init, update = update, view = view, subscriptions = fn _ = Sub.none }


init : (Model, Cmd Msg)
init =
    (Block.parse "# Hello", Cmd.none)


update : Msg -> Model -> (Model, Cmd Msg)
update _ model =
    (model, Cmd.none)


view : Model -> Element Msg
view blocks =
    Element.text (String.fromInt (List.length blocks))


expect
    List.length (Block.parse "# Hello\n\nSome *words*.") == 2
EOF
ok "$ws" check
ok "$ws/apps/blog" test
says "All (1) tests passed"

# P801 refuses libs/markdown (bundled package collision).
mkdir -p "$ws/libs/markdown"
printf '[package]\nexposes = ["M"]\n' > "$ws/libs/markdown/punk.toml"
expect_err "P801 libs/markdown" "$ws/apps/blog" src/Main.punk P801 'collides with bundled package' "punk.toml"
not_ok "$ws" check
says 'collides with bundled package "markdown"'
rm -rf "$ws/libs/markdown"

# P803 names every bundled package (json and markdown).
printf 'Bad = "markdow"\n' >> "$ws/apps/blog/punk.toml"
expect_err "P803 bundled list" "$ws/apps/blog" src/Main.punk P803 'bundled: json, markdown' "punk.toml"

echo "workspace.sh: ok"
