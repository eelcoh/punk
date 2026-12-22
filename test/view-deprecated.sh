#!/bin/sh
# P601 end to end: the translator's warning about the deprecated `View`
# reaches the user through the compiler's "Unused Variable" warning about
# `punk_p601_view`, which src/punk/roc/report.zig rewrites. A change in how
# Roc reports it (after a Roc sync) must fail here, not show users the raw
# warning. Then the fix of `punk check --json` must leave only the warning.
set -eu
cd "$(dirname "$0")/.."
punk=${PUNK:-zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R test/ui/view-deprecated "$work/app"
app=$work/app/src/Main.punk

status=0
"$punk" check --json "$app" > "$work/out.json" 2> "$work/err.txt" || status=$?
# With --json only errors fail the check; the JSON counts the warning.
if [ "$status" -ne 0 ]; then
    echo "view-deprecated: punk check --json exited with $status, expected 0 (a warning only)" >&2
    cat "$work/out.json" "$work/err.txt" >&2
    exit 1
fi
if grep -q punk_p601 "$work/out.json" "$work/err.txt"; then
    echo "view-deprecated: the compiler's raw warning about punk_p601_view reached the user" >&2
    cat "$work/out.json" >&2
    exit 1
fi
status=0
"$punk" check "$app" > "$work/plain.txt" 2>&1 || status=$?
if [ "$status" -ne 2 ] || grep -q punk_p601 "$work/plain.txt" || ! grep -q "P601:" "$work/plain.txt"; then
    echo "view-deprecated: punk check (exit $status) doesn't show P601 as it should" >&2
    cat "$work/plain.txt" >&2
    exit 1
fi
python3 -I - "$work/out.json" "$app" <<'PY'
import json, sys
out, app = sys.argv[1], sys.argv[2]
doc = json.load(open(out))
problems = doc["problems"]
assert doc["errors"] == 0 and doc["warnings"] == 1, doc
p = problems[0]
assert p["code"] == "P601" and p["severity"] == "warning", p
assert p["line"] == 6, p
fix = p["fix"]
assert fix is not None, p
# Apply the edits from the last to the first, as llms.txt says.
lines = open(app).read().split("\n")
for e in reversed(fix["edits"]):
    text = "\n".join(lines)
    def offset(line, col):
        return sum(len(l) + 1 for l in lines[: line - 1]) + col - 1
    a, b = offset(e["line"], e["column"]), offset(e["endLine"], e["endColumn"])
    assert text[a:b] == e["oldText"], (e, text[a:b])
    text = text[:a] + e["newText"] + text[b:]
    lines = text.split("\n")
fixed = "\n".join(lines)
assert "view : Model -> Element msg" in fixed and "import Platform.Element as Element\n" in fixed, fixed
open(app, "w").write(fixed)
PY
# Fixed, the module type-checks; only the warning about `View` is left.
status=0
"$punk" check --json "$app" > "$work/fixed.json" 2>&1 || status=$?
python3 -I - "$work/fixed.json" "$status" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
assert sys.argv[2] == "0", sys.argv[2]
assert doc["errors"] == 0 and [p["code"] for p in doc["problems"]] == ["P601"], doc
PY
echo "ok   P601: View warns, with a fix that type-checks"
