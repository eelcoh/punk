#!/bin/sh
# Golden tests: runs the punk examples listed in test/golden/cases.txt
# and compares their output (stdout, exit code and any file they write) with
# test/golden/expected/. Run from the repo root, after `zig build`
# and `sh test/setup.sh`:
#
#     sh test/golden.sh            check
#     sh test/golden.sh --update   write the expected output anew
#
# Server and terminal apps are type-checked here (their Rust hosts run their tests).
# A schema.sql next to an app has to be up to date (`punk check --schema`),
# and so does a capabilities.json, whose punk.toml allows no more than the app uses.
# It fails as well when a program in examples/ has no case, so that a
# new example cannot be forgotten, when a .punk file there is not laid out
# as `punk fmt` would, and when src/punk/llms.txt is out of date.
set -u

root=$(pwd)
roc="$root/zig-out/bin/punk"
golden="$root/test/golden"
update=no
[ "${1:-}" = "--update" ] && update=yes

if [ ! -x "$roc" ]; then
    echo "no $roc: run 'zig build' first"
    exit 1
fi

# The real path: on macOS /var is a link to /private/var, and Roc compares a
# module's path with the filesystem's spelling.
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT

failed=0
passed=0

# macOS has no timeout(1); Homebrew's coreutils call it gtimeout.
if command -v timeout > /dev/null; then limit="timeout 600"
elif command -v gtimeout > /dev/null; then limit="gtimeout 600"
else limit=""
fi

run_case() {
    name=$1 program=$2 stdin=${3:--}
    shift 2; [ $# -gt 0 ] && shift
    dir="$work/run"
    rm -rf "$dir"; mkdir -p "$dir"
    cp "$golden"/input/* "$dir/"
    ls "$dir" > "$work/before"
    actual="$work/actual"
    if [ "$stdin" = "-" ]; then input=/dev/null; else input="$golden/input/$stdin"; fi
    (cd "$dir" && $limit "$roc" "$root/examples/$program" "$@" < "$input" > "$actual" 2> "$work/stderr")
    code=$?
    echo "exit $code" >> "$actual"
    # Files the program wrote.
    for f in $(ls "$dir" | grep -vxF -f "$work/before"); do
        echo "--- $f" >> "$actual"
        cat "$dir/$f" >> "$actual"
        echo >> "$actual"
    done
    expected="$golden/expected/$name.out"
    if [ "$update" = yes ]; then
        mkdir -p "$(dirname "$expected")"
        cp "$actual" "$expected"
        echo "updated $name"
    elif [ ! -f "$expected" ]; then
        echo "FAIL $name: no expected output (run with --update)"
        failed=$((failed + 1))
    elif diff -u "$expected" "$actual" > "$work/diff"; then
        echo "ok   $name"
        passed=$((passed + 1))
    else
        echo "FAIL $name"
        sed 's/^/     /' "$work/diff"
        echo "     stderr:"
        sed 's/^/     /' "$work/stderr" | tail -n 30
        failed=$((failed + 1))
    fi
}

grep -v '^\s*#' "$golden/cases.txt" | grep -v '^\s*$' > "$work/cases"
while read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    run_case "$@"
done < "$work/cases"

# The app file a punk.toml names: its `main`, by default src/Main.punk
# for an [app] (ADR 0029).
manifest_main() {
    m=$(sed -n 's/^main = "\(.*\)"/\1/p' "$1")
    if [ -z "$m" ] && grep -q '^\[app\]' "$1"; then m=src/Main.punk; fi
    echo "$m"
}

# A server app (on platforms/server) or a terminal app (platforms/tui) can't
# run here: it is an archive that its Rust crate links and tests (cargo test
# in its server/ or tui/ folder, on ambit's spec or sim). Here it only has to
# type-check.
server_apps=$( (cd examples && grep -lE '^app.*platform "(server|tui)"' $(find . -type f -name '*.punk')
    # An app whose punk.toml says its platform: the file it names.
    for t in $(find . -name punk.toml); do
        grep -qE '^platform = "(server|tui)"' "$t" &&
            echo "$(dirname "$t")/$(manifest_main "$t")"
    done) | sed 's|^\./||' | sort)
for f in $server_apps; do
    if "$roc" check "examples/$f" > "$work/check" 2>&1; then
        echo "ok   check $f"
        passed=$((passed + 1))
    else
        echo "FAIL check $f"
        sed 's/^/     /' "$work/check" | tail -n 30
        failed=$((failed + 1))
    fi
    # Its top-level `expect`s do run: they are pure.
    if grep -q '^expect' "examples/$f"; then
        if "$roc" test "examples/$f" > "$work/test" 2>&1 && ! grep -q '\.roc' "$work/test"; then
            echo "ok   test $f"
            passed=$((passed + 1))
        else
            echo "FAIL test $f"
            sed 's/^/     /' "$work/test" | tail -n 30
            failed=$((failed + 1))
        fi
    fi
done

# The app in a folder: the file its punk.toml names, or the one with an app header.
app_in() {
    main=$(manifest_main "$1/punk.toml" 2>/dev/null)
    if [ -n "$main" ]; then
        echo "$1/$main"
    else
        grep -l '^app ' "$1"/*.punk 2>/dev/null | head -n 1
    fi
}

# Copy the source tree for the schema check, which can write schema.sql.
# Keep import paths intact, including nested modules, and the punk.toml
# that can say which file is the app.
check_schema() {
    schema=$1
    project=$(dirname "$schema")
    while [ "$project" != examples ] && [ "$project" != . ] && [ "$project" != / ] && [ ! -f "$project/punk.toml" ]; do
        project=$(dirname "$project")
    done
    if [ ! -f "$project/punk.toml" ]; then
        project=$(dirname "$schema")
    fi
    app=$(app_in "$project")
    [ -z "$app" ] && app=$(grep -l '^table ' "$project"/*.punk 2>/dev/null | head -n 1)
    copy="$work/schema/$project"
    if [ -z "$app" ]; then
        echo "FAIL $schema: no .punk file next to it declares an app or table"
        failed=$((failed + 1))
    elif ! mkdir -p "$copy" ||
        ! find "$project" \( -name target -o -name .git \) -prune -o \
            -type f \( -name '*.punk' -o -name '*.roc' -o -name '*.sql' -o -name punk.toml \) -exec sh -c '
                source_dir=$1 dest=$2
                shift 2
                for file do
                    target="$dest/${file#"$source_dir"/}"
                    mkdir -p "$(dirname "$target")" && cp "$file" "$target" || exit 1
                done
            ' sh "$project" "$copy" {} +; then
        echo "FAIL $schema: could not copy its source tree"
        failed=$((failed + 1))
    elif "$roc" check --schema "$copy/${app#"$project"/}" > "$work/schema.out" 2>&1 && grep -q 'is up to date' "$work/schema.out"; then
        echo "ok   schema $schema"
        passed=$((passed + 1))
    else
        echo "FAIL schema $schema: run '$roc check --schema $app'"
        sed 's/^/     /' "$work/schema.out" | tail -n 30
        failed=$((failed + 1))
    fi
}

find examples -name schema.sql | sort > "$work/schemas"
while IFS= read -r schema; do
    check_schema "$schema"
done < "$work/schemas"

# The capabilities.json of an app (in its project's .punk/, ADR 0029) has to
# be up to date too, and its punk.toml allows no more than the app uses
# (`punk check --schema` warns).
check_capabilities() {
    derived=$1
    project=$(dirname "$derived")
    while [ "$project" != examples ] && [ ! -f "$project/punk.toml" ]; do
        project=$(dirname "$project")
    done
    app=$(app_in "$project")
    copy="$work/capabilities/$project"
    if [ -z "$app" ] || [ ! -f "$project/punk.toml" ]; then
        echo "FAIL $derived: no app with a punk.toml"
        failed=$((failed + 1))
    elif ! mkdir -p "$copy" || ! find "$project" \( -name target -o -name .git \) -prune -o \
            -type f \( -name '*.punk' -o -name '*.roc' -o -name '*.sql' -o -name punk.toml -o -name capabilities.json -o -name mongo.json \) -exec sh -c '
                source_dir=$1 dest=$2
                shift 2
                for file do
                    target="$dest/${file#"$source_dir"/}"
                    mkdir -p "$(dirname "$target")" && cp "$file" "$target" || exit 1
                done
            ' sh "$project" "$copy" {} +; then
        echo "FAIL $derived: could not copy its source tree"
        failed=$((failed + 1))
    elif "$roc" check --schema "$copy/${app#"$project"/}" > "$work/capabilities.out" 2>&1 &&
        grep -q 'capabilities.json is up to date' "$work/capabilities.out" &&
        ! grep -q 'warning' "$work/capabilities.out"; then
        echo "ok   capabilities $derived"
        passed=$((passed + 1))
    else
        echo "FAIL capabilities $derived: run '$roc check --schema $app'"
        sed 's/^/     /' "$work/capabilities.out" | tail -n 30
        failed=$((failed + 1))
    fi
}

# Only in .punk/: the old place next to the app is gone (ADR 0029).
old_places=$(find examples -name capabilities.json ! -path '*/.punk/capabilities.json')
if [ -n "$old_places" ]; then
    echo "FAIL capabilities.json in its old place: run '$roc check --schema' on the app"
    echo "$old_places" | sed 's/^/     /'
    failed=$((failed + 1))
fi
find examples -name capabilities.json | sort > "$work/capabilities.list"
while IFS= read -r derived; do
    check_capabilities "$derived"
done < "$work/capabilities.list"

# A buffer can differ from the app on disk. Both modes need the nested
# module: the table row alias is defined there.
fmt_app="$golden/fmt/server/Server.punk"
check_schema test/golden/fmt/server/schema.sql
cp "$fmt_app" "$work/fmt.before"
sed 's/"ready"/"from the buffer"/' "$fmt_app" > "$work/fmt.expected"
sed '/^handle! _ _ =$/ {
    N
    s/\n    / /
}' "$work/fmt.expected" > "$work/fmt.input"
if ! cmp -s "$work/fmt.expected" "$work/fmt.input" &&
    "$roc" fmt --stdin --path "$fmt_app" < "$work/fmt.input" > "$work/fmt.out" 2> "$work/fmt.err" &&
    cmp -s "$work/fmt.expected" "$work/fmt.out" && cmp -s "$work/fmt.before" "$fmt_app"; then
    echo "ok   punk fmt --stdin with nested imports"
    passed=$((passed + 1))
else
    echo "FAIL punk fmt --stdin with nested imports"
    diff -u "$work/fmt.expected" "$work/fmt.out"
    cat "$work/fmt.err"
    failed=$((failed + 1))
fi

# The fixes of `punk check --json`, applied one at a time as an agent
# would (test/golden/fix/apply.py): each file ends up as its .fixed.punk,
# which checks without errors.
for broken in "$golden"/fix/*.punk; do
    case "$broken" in *.fixed.punk) continue ;; esac
    name=$(basename "$broken" .punk)
    cp "$broken" "$work/$name.punk"
    if python3 -I "$golden/fix/apply.py" "$roc" "$work/$name.punk" > "$work/$name.out" 2> "$work/$name.err" &&
        cmp -s "$golden/fix/$name.fixed.punk" "$work/$name.out" &&
        "$roc" check "$work/$name.punk" > /dev/null 2>&1; then
        echo "ok   punk check --json fixes $name"
        passed=$((passed + 1))
    else
        echo "FAIL punk check --json fixes $name"
        diff -u "$golden/fix/$name.fixed.punk" "$work/$name.out"
        cat "$work/$name.err"
        failed=$((failed + 1))
    fi
done

# Rule P503 (ADR 0012): an inline server app without punk.toml fails with P503
# and a zero-capability punk.toml creation fix in `punk check --json`; applying
# that fix lets a pure server pass and makes a capability-using server hit P501.
# `punk check --schema` still bootstraps a missing punk.toml, and single-file
# cli scripts continue to check without one.
p503_dir="$work/p503"
mkdir -p "$p503_dir/pure" "$p503_dir/clock" "$p503_dir/schema" "$p503_dir/cli"
cat > "$p503_dir/pure/Server.punk" <<'EOF'
app [Settings, main] { Platform: platform "server" }

import Platform.Config as Config
import Platform.Http exposing (Request, Response)


type alias Settings =
    {}


main =
    { settings = Config.succeed {}, handle! = handle! }


handle! : Settings -> Request => Response
handle! _ _ =
    { status = 200, headers = [], body = Str.toUtf8 "ok" }
EOF
cat > "$p503_dir/clock/Server.punk" <<'EOF'
app [Settings, main] { Platform: platform "server" }

import Platform.Clock as Clock
import Platform.Config as Config
import Platform.Http exposing (Request, Response)


type alias Settings =
    {}


main =
    { settings = Config.succeed {}, handle! = handle! }


handle! : Settings -> Request => Response
handle! _ _ =
    { status = 200, headers = [], body = Str.toUtf8 (String.fromInt (Clock.now! ())) }
EOF
cp "$p503_dir/clock/Server.punk" "$p503_dir/schema/Server.punk"
cat > "$p503_dir/cli/Script.punk" <<'EOF'
app [main!] { Platform: platform "cli" }

import Platform.Clock as Clock
import Platform.Stdout as Stdout


main! _ =
    Stdout.line! (String.fromInt (Clock.now! ()))
EOF

if python3 -I - "$roc" "$golden/fix/apply.py" "$p503_dir" <<'PY'
import json
import os
import subprocess
import sys

punk, apply_py, base = sys.argv[1], sys.argv[2], sys.argv[3]

def check_json(path):
    res = subprocess.run([punk, "check", "--json", path], capture_output=True, text=True)
    data = json.loads(res.stdout)
    return res.returncode, data

# 1. Pure server without punk.toml -> P503 with zero-capability fix -> passes after fix.
pure = os.path.join(base, "pure", "Server.punk")
code, data = check_json(pure)
assert code != 0, f"expected P503 failure for {pure}"
assert any(p["code"] == "P503" and p["fix"] for p in data["problems"]), data
subprocess.run([sys.executable, "-I", apply_py, punk, pure], check=True, stdout=subprocess.DEVNULL)
toml_path = os.path.join(base, "pure", "punk.toml")
assert os.path.exists(toml_path), "fix did not create punk.toml"
toml_text = open(toml_path).read()
assert "clock = false" in toml_text and "[app]" not in toml_text, toml_text
code, data = check_json(pure)
assert code == 0 and data["errors"] == 0, data

# 2. Server using Clock without punk.toml -> P503 -> zero-capability fix -> P501 (no escalation).
clock_app = os.path.join(base, "clock", "Server.punk")
code, data = check_json(clock_app)
assert code != 0 and any(p["code"] == "P503" and p["fix"] for p in data["problems"]), data
subprocess.run([sys.executable, "-I", apply_py, punk, clock_app], check=True, stdout=subprocess.DEVNULL)
code, data = check_json(clock_app)
assert code != 0 and any(p["code"] == "P501" for p in data["problems"]), data

# 3. `punk check --schema` still bootstraps punk.toml and capabilities.json.
schema_app = os.path.join(base, "schema", "Server.punk")
subprocess.run([punk, "check", "--schema", schema_app], check=True, stdout=subprocess.DEVNULL)
assert os.path.exists(os.path.join(base, "schema", "punk.toml"))
assert os.path.exists(os.path.join(base, "schema", ".punk", "capabilities.json"))
code, data = check_json(schema_app)
assert code == 0 and data["errors"] == 0, data

# 4. Single-file cli script using Clock without punk.toml still checks cleanly.
cli_app = os.path.join(base, "cli", "Script.punk")
code, data = check_json(cli_app)
assert code == 0 and data["errors"] == 0, data
PY
then
    echo "ok   P503 missing punk.toml on server apps (ADR 0012)"
    passed=$((passed + 1))
else
    echo "FAIL P503 missing punk.toml on server apps (ADR 0012)"
    failed=$((failed + 1))
fi

if printf 'broken = (\n' | "$roc" fmt --stdin --path "$fmt_app" > "$work/fmt.out" 2> "$work/fmt.err"; then
    echo "FAIL punk fmt --stdin: accepted invalid input"
    failed=$((failed + 1))
elif [ -s "$work/fmt.out" ] || ! grep -qF "$fmt_app:" "$work/fmt.err"; then
    echo "FAIL punk fmt --stdin: expected a diagnostic on stderr with the app path"
    failed=$((failed + 1))
else
    echo "ok   punk fmt --stdin diagnostics"
    passed=$((passed + 1))
fi

# Shadowing a top-level name is P709 (as in Elm and upstream Roc), reported
# by punk itself at the Punk binding.
cat >"$work/shadowing.punk" <<'EOF'
app [main!] { Platform: platform "cli" }

import Platform.Stdout as Stdout

message = "outer"

main! _ =
    message = "inner"
    Stdout.line! message
EOF
cat >"$work/parameter-shadowing.punk" <<'EOF'
app [main!] { Platform: platform "cli" }

import Platform.Stdout as Stdout

message = "outer"

render message =
    message

main! _ =
    Stdout.line! (render message)
EOF
check_shadowing() {
    name=$1
    location=$2
    source_line=$3
    if "$roc" check "$work/$name.punk" >"$work/$name.out" 2>&1 ||
        ! grep -qF 'P709:' "$work/$name.out" ||
        ! grep -qF "$name.punk:$location" "$work/$name.out" ||
        ! grep -qF "$source_line" "$work/$name.out"; then
        echo "FAIL $name diagnostic points at the Punk binding"
        cat "$work/$name.out"
        failed=$((failed + 1))
    else
        echo "ok   $name diagnostic points at the Punk binding"
        passed=$((passed + 1))
    fi
}
check_shadowing shadowing 8:5 'message = "inner"'
check_shadowing parameter-shadowing 7:8 'render message ='

# Extensible records across modules (#55): inline expects in both modules, and
# negative cases verifying the diagnostics reported today. maybe.punk has the
# tests of every builtin that returns a `Maybe` (ADR 0037).
for f in cookbook/extensible-records/src/Records.punk cookbook/extensible-records/src/Main.punk cookbook/checked-int/src/CheckedInt.punk maybe.punk; do
    if "$roc" test "examples/$f" >"$work/ext-test.out" 2>&1; then
        echo "ok   test $f"
        passed=$((passed + 1))
    else
        echo "FAIL test $f"
        cat "$work/ext-test.out"
        failed=$((failed + 1))
    fi
done

ext_dir="$work/extensible-records"
mkdir -p "$ext_dir/src"
cp examples/cookbook/extensible-records/punk.toml "$ext_dir/"
cp examples/cookbook/extensible-records/src/Records.punk "$ext_dir/src/"
cat >>"$ext_dir/src/Records.punk" <<'EOF'


sameShape : { a | name : Str } -> { a | name : Str } -> Bool
sameShape left right =
    left.name == right.name
EOF
# Not `sed -i`: macOS's takes the next argument as a suffix.
sed 's/, summary$/, sameShape, summary/' "$ext_dir/src/Records.punk" >"$work/Records.punk"
mv "$work/Records.punk" "$ext_dir/src/Records.punk"

check_extensible_err() {
    name=$1
    shift
    cat >"$ext_dir/src/Main.punk"
    if "$roc" check "$ext_dir/src/Main.punk" >"$work/ext-$name.out" 2>&1; then
        echo "FAIL extensible-records $name: expected check error"
        failed=$((failed + 1))
        return
    fi
    for needle in "$@"; do
        if ! grep -qF -- "$needle" "$work/ext-$name.out"; then
            echo "FAIL extensible-records $name: missing '$needle'"
            cat "$work/ext-$name.out"
            failed=$((failed + 1))
            return
        fi
    done
    echo "ok   extensible-records $name"
    passed=$((passed + 1))
}

check_extensible_err missing-field-read \
    'type mismatch' '{ _a | name : Str }' 'Hint: This record is missing the field: name' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Records


main! _ =
    Stdout.line! (Records.greet { title = "Elements" })
EOF

check_extensible_err missing-field-update \
    'type mismatch' '{ _a | count : Int }' 'Hint: This record is missing the field: count' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Records


main! _ =
    updated =
        Records.bump { name = "Ada" }

    Stdout.line! updated.name
EOF

check_extensible_err wrong-field-type-read \
    'type mismatch' 'Other code expects this to have the type:' 'Str' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Records


main! _ =
    Stdout.line! (Records.greet { name = 42, extra = True })
EOF

check_extensible_err wrong-field-type-update \
    'type mismatch' 'The type was determined to be:' 'Int' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Records


main! _ =
    updated =
        Records.bump { count = "one", extra = True }

    Stdout.line! updated.count
EOF

check_extensible_err change-field-type-on-update \
    'type mismatch' 'You cannot change the type of a record field with the record update' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout


changeType : { a | count : Int } -> { a | count : Str }
changeType r =
    { r | count = String.fromInt r.count }


main! _ =
    updated =
        changeType { count = 1, name = "Ada" }

    Stdout.line! "${updated.name}: ${updated.count}"
EOF

check_extensible_err add-unlisted-field-on-update \
    'type mismatch' 'This record does not have a field named count.' 'You cannot add new fields to a record with the record update syntax.' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout


badUpdate : { a | name : Str } -> { a | name : Str }
badUpdate r =
    { r | count = 1 }


main! _ =
    updated =
        badUpdate { name = "Ada", count = 0 }

    Stdout.line! updated.name
EOF

check_extensible_err same-row-var-different-records \
    'type mismatch' 'The first and second arguments of this call' '{ a | name : Str }, { a | name : Str } -> Bool' <<'EOF'
module Main exposing (main!)

import Platform.Stdout as Stdout
import Records


main! _ =
    user =
        { name = "Ada", email = "ada@example.com" }

    book =
        { name = "Elements", pages = 300 }

    Stdout.line! (Str.inspect (Records.sameShape user book))
EOF

# Every other app in examples/ (single-file or punk.toml CLI) needs at least
# one case in test/golden/cases.txt and must pass `punk check`.
cli_apps=$( (cd examples &&
    grep -lE '^app[[:space:]]*\[' $(find . -type f -name '*.punk')
    for t in $(find . -name punk.toml); do
        grep -qE '^platform = "cli"' "$t" &&
            echo "$(dirname "$t")/$(manifest_main "$t")"
    done) | sed 's|^\./||' | grep -vxF "$server_apps" | sort -u)
for f in $cli_apps; do
    if ! awk '{print $2}' "$work/cases" | grep -qxF "$f"; then
        echo "FAIL examples/$f has no case in test/golden/cases.txt"
        failed=$((failed + 1))
    fi
    if "$roc" check "examples/$f" > "$work/check" 2>&1; then
        echo "ok   check $f"
        passed=$((passed + 1))
    else
        echo "FAIL check $f"
        sed 's/^/     /' "$work/check" | tail -n 30
        failed=$((failed + 1))
    fi
done

# Only documented single-file CLI examples listed in test/golden/single-file-apps.txt
# may use the inline `app [...]` header; every other example uses `punk.toml` + `src/`.
grep -v '^\s*#' "$golden/single-file-apps.txt" | grep -v '^\s*$' | sort > "$work/allowed-headers"
(cd examples && grep -lE '^app[[:space:]]*\[' $(find . -type f -name '*.punk') | sed 's|^\./||' | sort) > "$work/actual-headers"
if diff -u "$work/allowed-headers" "$work/actual-headers" > "$work/headers.diff"; then
    echo "ok   example app headers match single-file-apps.txt"
    passed=$((passed + 1))
else
    echo "FAIL example app headers differ from test/golden/single-file-apps.txt:"
    echo "     use punk.toml + src/Main.punk for projects, or document single-file CLI scripts in single-file-apps.txt"
    sed 's/^/     /' "$work/headers.diff"
    failed=$((failed + 1))
fi

# Every punk.toml project in examples/ uses `main = "src/Main.punk"` and puts
# any Rust host crate under `.punk/host/` (not legacy `server/` or `tui/`).
layout_ok=yes
for t in $(find examples -name punk.toml | sort); do
    dir=$(dirname "$t")
    main=$(manifest_main "$t")
    if [ "$main" != "src/Main.punk" ]; then
        echo "FAIL layout $t: expected main = \"src/Main.punk\", got \"$main\""
        layout_ok=no
    fi
    if [ -d "$dir/server" ] || [ -d "$dir/tui" ]; then
        echo "FAIL layout $dir: legacy server/ or tui/ directory; move host crate to .punk/host/"
        layout_ok=no
    fi
done
if [ "$layout_ok" = yes ]; then
    echo "ok   example project layout (src/Main.punk and .punk/host/)"
    passed=$((passed + 1))
else
    failed=$((failed + 1))
fi

# Every .punk file in examples/ is formatted as `punk fmt` lays it out.
unformatted=$("$roc" fmt --check $(find examples -type f -name '*.punk' | sort) 2>&1)
if [ $? -ne 0 ]; then
    echo "FAIL punk fmt --check:"
    echo "$unformatted" | sed 's/^/     /'
    failed=$((failed + 1))
else
    echo "ok   punk fmt --check"
    passed=$((passed + 1))
fi

# src/punk/llms.txt is generated from the source; it must be up to date.
if python3 src/punk/gen_llms.py --check; then
    echo "ok   llms.txt up to date"
    passed=$((passed + 1))
else
    echo "FAIL llms.txt: run python3 src/punk/gen_llms.py"
    failed=$((failed + 1))
fi

# src/punk/builtin_members.zig is generated from the Builtin.roc this punk
# is built with: after a Roc sync it must follow (#406).
if python3 src/punk/gen_stdlib.py --members "$root/zig-out/share/roc/Builtin.roc" | cmp -s - src/punk/builtin_members.zig; then
    echo "ok   builtin_members.zig up to date"
    passed=$((passed + 1))
else
    echo "FAIL builtin_members.zig: run python3 src/punk/gen_stdlib.py --members zig-out/share/roc/Builtin.roc > src/punk/builtin_members.zig"
    failed=$((failed + 1))
fi

# src/punk/builtin_sigs.roc holds the signatures of the same Builtin.roc,
# for the type checker in the translator (#432).
if zig run src/punk/gen_builtin_sigs.zig -- "$root/zig-out/share/roc/Builtin.roc" | cmp -s - src/punk/builtin_sigs.roc; then
    echo "ok   builtin_sigs.roc up to date"
    passed=$((passed + 1))
else
    echo "FAIL builtin_sigs.roc: run zig run src/punk/gen_builtin_sigs.zig -- zig-out/share/roc/Builtin.roc > src/punk/builtin_sigs.roc"
    failed=$((failed + 1))
fi

# src/punk/platform_members.zig is generated from the platforms' .roc
# files: a change there must regenerate it (#421).
if python3 src/punk/gen_platform_members.py | cmp -s - src/punk/platform_members.zig; then
    echo "ok   platform_members.zig up to date"
    passed=$((passed + 1))
else
    echo "FAIL platform_members.zig: run python3 src/punk/gen_platform_members.py > src/punk/platform_members.zig"
    failed=$((failed + 1))
fi

# packages/json/published.txt pins the published eelcoh/punk-json release URL;
# keep this check cheap and deterministic (URL format + punk.toml version).
# Actual source drift is checked weekly by .github/workflows/punk-json-drift.yml
# so PRs changing packages/json/ are never blocked (#113).
published_url=$(tr -d '\r\n' < packages/json/published.txt)
published_re='^https://github\.com/eelcoh/punk-json/releases/download/v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)/[1-9A-HJ-NP-Za-km-z]{40,50}\.tar\.zst$'
toml_version=$(sed -n 's/^version = "\(.*\)"$/\1/p' packages/json/punk.toml | head -n 1)
if ! printf '%s\n' "$published_url" | grep -qE "$published_re"; then
    echo "FAIL packages/json/published.txt is not a valid eelcoh/punk-json bundle URL:"
    echo "     $published_url"
    failed=$((failed + 1))
else
    published_version=$(printf '%s\n' "$published_url" | sed -E 's#^.*/download/v([^/]+)/.*$#\1#')
    if [ "$published_version" = "$toml_version" ]; then
        echo "ok   packages/json/published.txt matches punk.toml version"
        passed=$((passed + 1))
    else
        echo "FAIL packages/json/published.txt version ($published_version) does not match packages/json/punk.toml ($toml_version)"
        failed=$((failed + 1))
    fi
fi

# Failing expects in imported modules, workspace libraries and nested modules
# report their `.punk` path, source position and snippet, with no `.roc` path
# anywhere in `punk test` output (#582).
test_positions_ok=yes
repro="$work/test-pos-repro"
mkdir -p "$repro/src"
printf '[app]\nplatform = "cli"\n' > "$repro/punk.toml"
cat > "$repro/src/One.punk" <<'EOF'
module One exposing (x, checkPos)


x : Int
x =
    1


expect x == 2


expect
    firstVal = 1
    secondVal = 2
    firstVal == secondVal


checkPos : Int -> Int
checkPos n =
    expect n > 0
    n


expect x == 1
EOF
cat > "$repro/src/Main.punk" <<'EOF'
module Main exposing (main!)

import One
import Platform.Stdout as Stdout


z : Int
z =
    3


expect z == 4


expect One.checkPos -1 == -1


main! _ =
    Stdout.line! (String.fromInt (One.x + z))
EOF
if (cd "$repro" && "$roc" test --verbose src/Main.punk > "$work/tpos.out" 2> "$work/tpos.err"); then
    echo "FAIL test positions (repro): expected non-zero exit"
    test_positions_ok=no
else
    cat "$work/tpos.out" "$work/tpos.err" > "$work/tpos.all"
    for want in \
        "src/One.punk:9:1" \
        "src/One.punk:12:1" \
        "firstVal = 1" \
        "src/One.punk:20:5" \
        "src/Main.punk:12:1" \
        "PASS: src/Main.punk:15" \
        "PASS: src/One.punk:24"; do
        if ! grep -qF "$want" "$work/tpos.all"; then
            echo "FAIL test positions (repro): missing '$want'"
            sed 's/^/     /' "$work/tpos.all"
            test_positions_ok=no
        fi
    done
    if grep -q '\.roc' "$work/tpos.all" || grep -qF 'expect {' "$work/tpos.all"; then
        echo "FAIL test positions (repro): leaked .roc path or translated snippet"
        sed 's/^/     /' "$work/tpos.all"
        test_positions_ok=no
    fi
fi
if (cd "$repro" && FORCE_COLOR=1 "$roc" test src/Main.punk > "$work/tpos-color.out" 2> "$work/tpos-color.err"); then
    echo "FAIL test positions (color): expected non-zero exit"
    test_positions_ok=no
else
    cat "$work/tpos-color.out" "$work/tpos-color.err" > "$work/tpos-color.all"
    if grep -q '\.roc' "$work/tpos-color.all" || ! grep -qF 'One.punk' "$work/tpos-color.all" || ! grep -qF ':9:1' "$work/tpos-color.all"; then
        echo "FAIL test positions (color): unexpected output"
        sed 's/^/     /' "$work/tpos-color.all"
        test_positions_ok=no
    fi
fi

ws_pos="$work/test-pos-ws"
mkdir -p "$ws_pos/libs/domain/src/Nested" "$ws_pos/apps/cli/src"
cat > "$ws_pos/punk.toml" <<'EOF'
[workspace]
punk = "dev"
members = ["apps/cli"]
EOF
cat > "$ws_pos/libs/domain/punk.toml" <<'EOF'
[package]
name = "domain"
version = "1.0.0"
source-dir = "src"
exposes = ["Score", "Nested.Rule"]
EOF
cat > "$ws_pos/libs/domain/src/Score.punk" <<'EOF'
module Score exposing (points, checkScore)


points : Int
points =
    3


expect points == 4


checkScore : Int -> Int
checkScore n =
    expect n > 0
    n
EOF
cat > "$ws_pos/libs/domain/src/Nested/Rule.punk" <<'EOF'
module Nested.Rule exposing (bonus)


bonus : Int
bonus =
    5


expect bonus == 6
EOF
cat > "$ws_pos/apps/cli/punk.toml" <<'EOF'
[app]
platform = "cli"

[packages]
Domain = "domain"
EOF
cat > "$ws_pos/apps/cli/src/Main.punk" <<'EOF'
module Main exposing (main!)

import Domain.Nested.Rule as Rule
import Domain.Score as Score
import Platform.Stdout as Stdout


expect Score.points + Rule.bonus == 99


expect Score.checkScore -1 == -1


main! _ =
    Stdout.line! (String.fromInt (Score.points + Rule.bonus))
EOF
if (cd "$ws_pos" && "$roc" test > "$work/tws.out" 2> "$work/tws.err"); then
    echo "FAIL test positions (workspace root): expected non-zero exit"
    test_positions_ok=no
else
    cat "$work/tws.out" "$work/tws.err" > "$work/tws.all"
    for want in \
        "libs/domain/src/Score.punk:9:1" \
        "libs/domain/src/Nested/Rule.punk:9:1" \
        "apps/cli/src/Main.punk:8:1" \
        "libs/domain/src/Score.punk:14:5"; do
        if ! grep -qF "$want" "$work/tws.all"; then
            echo "FAIL test positions (workspace root): missing '$want'"
            sed 's/^/     /' "$work/tws.all"
            test_positions_ok=no
        fi
    done
    if grep -q '\.roc' "$work/tws.all"; then
        echo "FAIL test positions (workspace root): leaked .roc path"
        sed 's/^/     /' "$work/tws.all"
        test_positions_ok=no
    fi
fi
if (cd "$ws_pos/libs/domain" && "$roc" test > "$work/tlib.out" 2> "$work/tlib.err"); then
    echo "FAIL test positions (workspace lib): expected non-zero exit"
    test_positions_ok=no
else
    cat "$work/tlib.out" "$work/tlib.err" > "$work/tlib.all"
    for want in "src/Score.punk:9:1" "src/Nested/Rule.punk:9:1"; do
        if ! grep -qF "$want" "$work/tlib.all"; then
            echo "FAIL test positions (workspace lib): missing '$want'"
            sed 's/^/     /' "$work/tlib.all"
            test_positions_ok=no
        fi
    done
    if grep -q '\.roc' "$work/tlib.all"; then
        echo "FAIL test positions (workspace lib): leaked .roc path"
        sed 's/^/     /' "$work/tlib.all"
        test_positions_ok=no
    fi
fi
if (cd "$ws_pos/apps/cli" && "$roc" test > "$work/tapp.out" 2> "$work/tapp.err"); then
    echo "FAIL test positions (workspace app): expected non-zero exit"
    test_positions_ok=no
else
    cat "$work/tapp.out" "$work/tapp.err" > "$work/tapp.all"
    for want in "src/Main.punk:8:1" "../../libs/domain/src/Score.punk:14:5"; do
        if ! grep -qF "$want" "$work/tapp.all"; then
            echo "FAIL test positions (workspace app): missing '$want'"
            sed 's/^/     /' "$work/tapp.all"
            test_positions_ok=no
        fi
    done
    if grep -q '\.roc' "$work/tapp.all"; then
        echo "FAIL test positions (workspace app): leaked .roc path"
        sed 's/^/     /' "$work/tapp.all"
        test_positions_ok=no
    fi
fi
# Streaming: PASS and the first failure report must reach stdout/stderr while
# the test process is still running, so a hung or Ctrl-C'd run doesn't lose them.
cat > "$work/fake-stream-roc" <<'SH'
#!/bin/sh
printf 'PASS: src/One.roc:5\n'
printf '\n── ✗ fail ────────────────────────────────────────────────────── src/One.roc:5:5\n\nexpect x == 2\n^^^^^^^^^^^^^\n' >&2
printf '%s\n' "$$" > "$PUNK_STREAM_CHILD_PID"
exec sleep 30
SH
chmod +x "$work/fake-stream-roc"
: > "$work/tstream.out"
: > "$work/tstream.err"
rm -f "$work/tstream.child.pid"
(cd "$repro" && PUNK_STREAM_CHILD_PID="$work/tstream.child.pid" exec "$root/zig-out/libexec/punk-project" "$work/fake-stream-roc" compile test src/Main.punk > "$work/tstream.out" 2> "$work/tstream.err") &
stream_pid=$!
stream_seen=no
stream_ticks=0
while [ "$stream_ticks" -lt 100 ]; do
    if grep -qF "PASS: src/One.punk:9" "$work/tstream.out" &&
        grep -qF "src/One.punk:9:1" "$work/tstream.err" &&
        grep -qF "expect x == 2" "$work/tstream.err"; then
        stream_seen=yes
        break
    fi
    if ! kill -0 "$stream_pid" 2>/dev/null; then
        break
    fi
    sleep 0.05
    stream_ticks=$((stream_ticks + 1))
done
if ! kill -0 "$stream_pid" 2>/dev/null; then
    echo "FAIL test positions (streaming): process exited before output was observed live"
    test_positions_ok=no
fi
if [ -f "$work/tstream.child.pid" ]; then
    kill "$(cat "$work/tstream.child.pid")" 2>/dev/null || true
fi
kill "$stream_pid" 2>/dev/null || true
wait "$stream_pid" 2>/dev/null || true
if [ "$stream_seen" != yes ] || grep -q '\.roc' "$work/tstream.out" "$work/tstream.err"; then
    echo "FAIL test positions (streaming): expected rewritten PASS and fail before exit"
    sed 's/^/  out| /' "$work/tstream.out"
    sed 's/^/  err| /' "$work/tstream.err"
    test_positions_ok=no
fi
if [ "$test_positions_ok" = yes ]; then
    echo "ok   punk test reports .punk paths and positions (#582)"
    passed=$((passed + 1))
else
    failed=$((failed + 1))
fi

[ "$update" = yes ] && exit 0
echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
