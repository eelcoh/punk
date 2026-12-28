#!/bin/sh
# Runs `cargo ambit check` on every punk host workspace, plus verifies the
# Hermit CLI spike's `attack-surface.md` (whose build.rs needs PUNK_APP_OBJECTS).
#
# Needs `cargo-ambit` (from the pinned eelcoh/ambit commit) and `cargo-acl`
# (0.9.0, with Bubblewrap on Linux) on PATH.
set -eu

root=$(pwd)
python3 test/ambit-pins.py "$(sh tools/new/ambit-rev.sh "$root")"
if [ "${1:-}" = --pins-only ]; then
    exit 0
fi
# Cackle builds the Postgres crate in isolation. Check compiler and renderer
# fixture and keyword consistency before entering that sandbox.
cmp src/punk/query-ir-direct.tsv platforms/server/postgres/tests/fixtures/query-ir-direct.tsv
cmp src/punk/query-ir-direct-schema.json platforms/server/postgres/tests/fixtures/query-ir-direct-schema.json
python3 - <<'CHECK_QUERY_IR'
import re
from pathlib import Path

zig = Path("src/punk/query.zig").read_text().split("const sql_keywords = ", 1)[1].split("};", 1)[0]
rust = Path("platforms/server/postgres/src/query_ir.rs").read_text().split("const KEYWORDS:", 1)[1].split("];", 1)[0]
if re.findall(r'"([^"]+)"', zig) != re.findall(r'"([^"]+)"', rust):
    raise SystemExit("The query IR renderer's SQL keywords differ from the compiler's")
CHECK_QUERY_IR
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/target/ambit}"
case "$CARGO_TARGET_DIR" in
    /*) ;;
    *) CARGO_TARGET_DIR="$root/$CARGO_TARGET_DIR" ;;
esac

for dir in \
    platforms/cli/host \
    platforms/server/host \
    platforms/server/telemetry \
    platforms/server/telemetry-runtime \
    platforms/server/telemetry-tracing \
    platforms/server/http \
    platforms/server/postgres \
    platforms/server/mongo \
    platforms/server/hermit \
    platforms/server/microvm \
    platforms/tui/host \
    platforms/text/host \
    platforms/browser/host; do
    echo "=== cargo ambit check: $dir ==="
    (cd "$dir" && cargo ambit check)
done

# platforms/cli/hermit is a Hermit spike whose build.rs requires PUNK_APP_OBJECTS
# from a compiled Roc app; verify its attack-surface report directly.
echo "=== cargo ambit report check: platforms/cli/hermit ==="
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
cp platforms/cli/hermit/attack-surface.md "$tmp"
(cd platforms/cli/hermit && cargo ambit report)
if ! cmp -s "$tmp" platforms/cli/hermit/attack-surface.md; then
    mv "$tmp" platforms/cli/hermit/attack-surface.md
    echo "platforms/cli/hermit/attack-surface.md is out of date; run 'cargo ambit report' and commit it" >&2
    exit 1
fi
echo "attack surface: platforms/cli/hermit/attack-surface.md is up to date"
