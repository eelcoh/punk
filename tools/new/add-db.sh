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
for path in punk.toml README.md src .punk .punk/scaffold.lock .punk/host \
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
sh "$here/new.sh" server "$app" "$tmp/original" >/dev/null
sh "$here/new.sh" server --db "$database" "$app" "$tmp/updated" >/dev/null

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
for path in README.md .punk/host/Cargo.toml .punk/host/src/lib.rs .punk/host/src/main.rs \
    .punk/host/src/hermit.rs .punk/host/tests/punk.rs .punk/host/unikernel.sh; do
    before=$tmp/original/$path
    after=$tmp/updated/$path
    [ -f "$before" ] || before=/dev/null
    [ -f "$after" ] || after=/dev/null
    cmp -s "$before" "$after" && continue
    show_diff "$path" "$before" "$after"
    if [ "$before" = /dev/null ]; then
        [ ! -e "$path" ] || edited=yes
    else
        matches_scaffold "$path" "$before" || edited=yes
    fi
done

case "$database" in
    postgres) schema=src/schema.sql ;;
    mongo) schema=src/mongo.json ;;
esac
show_diff "$schema" /dev/null "$tmp/updated/$schema"
[ "$edited" = no ] || die "the local scaffold differs from this version. See the manual database setup guide."
