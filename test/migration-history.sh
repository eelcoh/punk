#!/bin/sh
# Generate the Notes tutorial migration from version 1 and retain its source.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp examples/tutorial/notes/Notes.punk examples/tutorial/notes/punk.toml "$work/"
cp examples/tutorial/notes-v1/schema.sql "$work/schema.sql"
cd "$work"
cp Notes.punk app.punk
cat >> Notes.punk <<'EOF'

migrate notes
    fn old = { old | created = Time.millisToPosix 0 }
EOF

"$punk" fmt Notes.punk
"$punk" check --schema Notes.punk
cmp schema.sql "$root/examples/tutorial/notes/schema.sql"
record=migrations/0002.punk
grep -Fxq 'migrate notes' "$record"
grep -Fxq '    fn old = { old | created = Time.millisToPosix 0 }' "$record"
python3 - "$record" <<'PY'
import hashlib
import sys
from pathlib import Path

schema = Path("schema.sql").read_bytes()
version = schema[schema.index(b"-- punk version 2\n"):].rstrip()
assert f"-- SQL SHA-256: {hashlib.sha256(version).hexdigest()}" in Path(sys.argv[1]).read_text()
PY
cp "$record" saved-migration.punk
cp schema.sql saved-schema.sql
cp Notes.punk draft.punk

# After archiving, the live module drops the directive. A check stays a no-op.
cp app.punk Notes.punk
"$punk" check --schema Notes.punk
cmp saved-migration.punk "$record"
cmp saved-schema.sql schema.sql

# If writing the SQL was interrupted, an identical archive can be reused.
cp "$root/examples/tutorial/notes-v1/schema.sql" schema.sql
cp draft.punk Notes.punk
"$punk" check --schema Notes.punk
cmp saved-migration.punk "$record"
cmp saved-schema.sql schema.sql

# A different record for the same version leaves the executable history alone.
cp "$root/examples/tutorial/notes-v1/schema.sql" schema.sql
printf '%s\n' '-- conflicting migration' > "$record"
if "$punk" check --schema Notes.punk > result.txt 2>&1 ||
    ! grep -Fq 'already contains a different migration for version 2' result.txt; then
    cat result.txt >&2
    exit 1
fi
cmp "$root/examples/tutorial/notes-v1/schema.sql" schema.sql
grep -Fxq -- '-- conflicting migration' "$record"
