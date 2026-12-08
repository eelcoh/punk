#!/bin/sh
# Preview the scaffold edits for adding a database to an existing server.
set -eu

project_cli=$1
compiler=$2
shift 2
here=$(cd "$(dirname "$0")" && pwd)

die() { printf 'punk add db: %s\n' "$*" >&2; exit 1; }
usage() { printf '%s\n' 'Usage: punk add db postgres|mongo --dry-run'; }

case "${1:-}" in
    -h | --help) usage; exit 0 ;;
esac
[ "$#" -eq 3 ] && [ "$1" = db ] && [ "$3" = --dry-run ] || { usage >&2; exit 2; }
database=$2
case "$database" in
    postgres | mongo) ;;
    *) die "choose postgres or mongo" ;;
esac

# Only read fixed scaffold paths, and refuse symlinked components before
# inspecting any project file.
for path in punk.toml src .punk .punk/scaffold.lock .punk/host \
    .punk/host/src .punk/host/tests .punk/host/Cargo.toml .punk/host/src/lib.rs \
    .punk/host/src/main.rs .punk/host/src/hermit.rs .punk/host/tests/punk.rs \
    .punk/host/unikernel.sh src/schema.sql src/mongo.json; do
    [ ! -L "$path" ] || die "$path is a symlink"
done

app=$("$project_cli" "$compiler" scaffold-name)
for path in src/schema.sql src/mongo.json; do
    [ ! -e "$path" ] || die "$path already exists. See the manual database setup guide."
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
PUNK_SCAFFOLD_PREVIEW=1 sh "$here/new.sh" server "$app" "$tmp/original" >/dev/null
PUNK_SCAFFOLD_PREVIEW=1 sh "$here/new.sh" server --db "$database" "$app" "$tmp/updated" >/dev/null

# A matching generator version is required to plan changes using its templates.
if [ -e .punk/scaffold.lock ]; then
    [ -f .punk/scaffold.lock ] || die ".punk/scaffold.lock is not a regular file"
    recorded=$(sed -n '1p' .punk/scaffold.lock)
    current=$(sed -n '1p' "$tmp/original/.punk/scaffold.lock")
    [ "$recorded" = "$current" ] ||
        die "scaffold records ${recorded:-no version}, generator uses $current. See the manual database setup guide."
fi

# Present only generated templates. The real manifest may contain custom
# settings, so preview the exact lines to be appended without reading them
# back into the diff.
cp "$tmp/original/punk.toml" "$tmp/updated/punk.toml"
cat "$here/server/$database.toml" >> "$tmp/updated/punk.toml"

show_diff() {
    diff -U 0 -L "a/$1" -L "b/$1" "$2" "$3" || [ "$?" -eq 1 ]
}

matches_scaffold() {
    [ -f "$1" ] || return 1
    if [ ! -f .punk/scaffold.lock ]; then
        cmp -s "$2" "$1"
        return
    fi
    expected=$(awk -v path="$1" '$2 == path && length($1) == 64 { print $1 }' .punk/scaffold.lock)
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum < "$1") || return 1
    else
        actual=$(shasum -a 256 < "$1") || return 1
    fi
    [ "$expected" = "${actual%% *}" ]
}

show_diff punk.toml "$tmp/original/punk.toml" "$tmp/updated/punk.toml"
edited=no
for path in .punk/host/Cargo.toml .punk/host/src/lib.rs .punk/host/src/main.rs \
    .punk/host/src/hermit.rs .punk/host/tests/punk.rs .punk/host/unikernel.sh; do
    before=$tmp/original/$path
    after=$tmp/updated/$path
    [ -f "$before" ] || before=/dev/null
    [ -f "$after" ] || after=/dev/null
    cmp -s "$before" "$after" && continue
    if [ "$before" = /dev/null ]; then
        [ ! -e "$path" ] || edited=yes
    elif matches_scaffold "$path" "$before"; then
        before=$path
    else
        edited=yes
    fi
    show_diff "$path" "$before" "$after"
done

case "$database" in
    postgres) schema=src/schema.sql ;;
    mongo) schema=src/mongo.json ;;
esac
show_diff "$schema" /dev/null "$tmp/updated/$schema"
[ "$edited" = no ] || die "the local scaffold differs from this version. See the manual database setup guide."
printf '%s\n' "Database setup instructions: see the punk server guide for $database. README.md is preserved." >&2
