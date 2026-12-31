#!/bin/sh
# A crash of the Roc compiler doesn't hide the errors of the program (#615):
# `punk check`, `build` and `test` print the type errors, and `punk check`
# answers for a program without them.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
project_cli=$(dirname "$punk")/../libexec/punk-project
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    echo "compiler-crash.sh: $*" >&2
    sed 's/^/  | /' "$work/out" "$work/err" >&2
    exit 1
}

# run CODE COMMAND...: runs it and expects the exit code.
run() {
    want=$1
    shift
    code=0
    "$@" > "$work/out" 2> "$work/err" || code=$?
    [ "$code" -eq "$want" ] || fail "exit code $code, not $want: $*"
}

# First with a stand-in for the compiler, so that these stay tests when Roc
# fixes the crashes we know: it crashes, unless asked for the other way.
cat > "$work/roc" <<'SH'
#!/bin/sh
# The report of arithmetic that a check starts with (#511).
[ -z "${PUNK_ARITHMETIC:-}" ] || { echo "the report"; exit 0; }
case "$*" in
    *Slow.punk*) echo "warning before" >&2; kill -TERM $$ ;;
    *--specialize=yes*)
        [ "$1" = check ] || exit 9
        case "$*" in
            *Wrong.punk*) echo '{"errors": 1}'; echo "TYPE ERROR" >&2; exit 1 ;;
            *Worse.punk*) echo "SECOND CRASH" >&2; kill -ABRT $$ ;;
            *) echo '{"errors": 0}'; exit 0 ;;
        esac ;;
    *Fine.punk*) echo "answer"; echo "a note" >&2; exit 2 ;;
esac
printf 'a warning\n\nRoc hit an internal compiler error. Sorry.\n\nthread 7 panic: no such thing\n' >&2
kill -ABRT $$
SH
chmod +x "$work/roc"
compile() {
    code=$1
    shift
    run "$code" "$project_cli" "$work/roc" compile "$@"
}

compile 1 check --json Wrong.punk
[ "$(cat "$work/out")" = '{"errors": 1}' ] || fail "the JSON of the second check is not the output"
grep -q "TYPE ERROR" "$work/err" || fail "check hides the type error"
grep -q "a warning" "$work/err" || fail "check loses what came before the crash"
grep -q "also crashed on this program (no such thing)" "$work/err" || fail "check doesn't tell of the crash"
if grep -q "Roc hit" "$work/err"; then fail "check shows the report of the crash above the errors"; fi
for command in build test; do
    compile 1 "$command" Wrong.punk
    grep -q "TYPE ERROR" "$work/err" || fail "$command hides the type error"
    [ ! -s "$work/out" ] || fail "$command prints the output of the check"
    # Without type errors the crash is the answer.
    compile 134 "$command" Right.punk
    grep -q "Roc hit" "$work/err" || fail "$command hides the crash"
done
compile 0 check Right.punk
grep -q "the types are right, but the Roc compiler crashed" "$work/err" || fail "check hides the crash"
compile 134 check Worse.punk
grep -q "no such thing" "$work/err" || fail "check hides a crash that it can't get around"
# Nothing changes without a crash, or for a crash the user asked for.
compile 2 check Fine.punk
[ "$(cat "$work/out" "$work/err")" = "the report
answer
a note" ] || fail "check changes the output of the compiler"
compile 134 check --specialize=no Wrong.punk
grep -q "Roc hit" "$work/err" || fail "check --specialize=no hides the crash"
compile 143 check Slow.punk

# Then with Roc, on the program of #615 with a type error in it.
cp -R test/roc-known-failing/615-boxy-literal "$work/app"
cd "$work/app"
run 0 "$punk" check Main.punk
printf '\n\nwrong : Int\nwrong =\n    "text"\n' >> Pad.punk
for command in check "build --opt=size --output=$work/app/out" test; do
    # shellcheck disable=SC2086 # the options of build are words
    run 1 "$punk" $command Main.punk
    grep -q "type mismatch.*Pad.punk" "$work/err" || fail "punk $command hides the type error"
done
run 1 "$punk" check --json Main.punk
python3 - "$work/out" <<'PY' || fail "wrong problems in --json"
import json, sys
d = json.load(open(sys.argv[1]))
assert [(p["code"], p["file"]) for p in d["problems"]] == [("roc/type-mismatch", "Pad.punk")], d
PY
# The project form, and `punk fix`, which reads that JSON.
printf '[app]\nname = "crash"\nplatform = "cli"\nmain = "Main.punk"\n' > punk.toml
sed 's/^app .*/module Main exposing (main)/; s/^main! _ =/main _ =/' Main.punk > main.tmp && mv main.tmp Main.punk
run 1 "$punk" check
grep -q "type mismatch.*Pad.punk" "$work/err" || fail "punk check of the project hides the type error"
"$punk" fix --check > "$work/out" 2> "$work/err" || true
if grep -q "gave no report" "$work/err"; then fail "punk fix has no report"; fi

echo "compiler-crash.sh: a crash of the compiler hides no type errors"
