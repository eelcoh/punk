#!/bin/sh
# `punk check` reports the errors of every top-level definition of a file
# in one run, not only the first (#436): punk's own errors first, all of
# them, in the report and as separate problems in `--json`; once those are
# fixed, the type errors of every definition.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

fail() {
    echo "check-all-errors.sh: $*" >&2
    exit 1
}

# A name error (P708) between two errors the translator finds itself (P702).
cat > main.punk <<'PUNK'
app [main!] { Platform: platform "cli" }

import Platform.Stdout as Stdout


a : Str
a =
    Stdin.line


b : I64
b =
    lenght [ 1 ]


c : Str
c =
    Stdin.line


main! = fn _ =
    Stdout.line! "hi"
PUNK

if "$punk" check main.punk > out 2> err; then fail "a file with errors passed"; fi
grep -q "There are 3 errors in" err || fail "the report does not count 3 errors: $(cat err)"
for want in "P702: Stdin is not imported" "P708: 'lenght' is not defined"; do
    grep -q "$want" err || fail "the report misses '$want': $(cat err)"
done
[ "$(grep -c "P702: Stdin is not imported" err)" -eq 2 ] || fail "the report misses an error of c: $(cat err)"

if "$punk" check --json main.punk > json 2> err; then fail "a file with errors passed with --json"; fi
python3 - json <<'PY' || fail "wrong problems in --json: $(cat json)"
import json, sys
d = json.load(open(sys.argv[1]))
got = [(p["code"], p["line"]) for p in d["problems"]]
assert d["errors"] == 3, d["errors"]
assert got == [("P702", 8), ("P708", 13), ("P702", 18)], got
# Each problem has its own message and fix.
assert "lenght" in d["problems"][1]["message"] and "Stdin" not in d["problems"][1]["message"]
assert d["problems"][1]["fix"] is None
for p in (d["problems"][0], d["problems"][2]):
    assert p["fix"]["title"] == "Import Platform.Stdin as Stdin", p["fix"]
    assert p["fix"]["edits"][0]["newText"].startswith("import Platform.Stdin as Stdin")
PY

# Without punk's errors, the type errors of two definitions show together.
cat > main.punk <<'PUNK'
app [main!] { Platform: platform "cli" }

import Platform.Stdout as Stdout


a : Str
a =
    5


b : I64
b =
    1


c : Str
c =
    6


main! = fn _ =
    Stdout.line! "hi"
PUNK
if "$punk" check --json main.punk > json 2> err; then fail "a file with type errors passed"; fi
python3 - json <<'PY' || fail "wrong type errors in --json: $(cat json)"
import json, sys
d = json.load(open(sys.argv[1]))
lines = sorted(p["line"] for p in d["problems"] if p["severity"] == "error")
assert lines == [8, 18], lines
PY
echo "check-all-errors.sh: every definition's errors in one run"
