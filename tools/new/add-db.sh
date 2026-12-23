#!/bin/sh
# Plan and apply scaffold edits for adding a database to an existing server.
set -eu

project_cli=$1
compiler=$2
shift 2
here=$(cd "$(dirname "$0")" && pwd)

die() { printf 'punk add db: %s\n' "$*" >&2; exit 1; }
usage() { printf '%s\n' 'Usage: punk add db postgres|mongo [--dry-run|--yes]'; }

case "${1:-}" in
    -h | --help) usage; exit 0 ;;
esac
[ "$#" -ge 2 ] && [ "$#" -le 3 ] && [ "$1" = db ] || { usage >&2; exit 2; }
database=$2
mode=${3:-}
case "$mode" in
    '' | --dry-run | --yes) ;;
    *) usage >&2; exit 2 ;;
esac
case "$database" in
    postgres | mongo) ;;
    *) die "choose postgres or mongo" ;;
esac

# Only read fixed scaffold paths, and refuse symlinked components before
# inspecting any project file.
. "$here/scaffold-files.sh"
check_paths() {
    for path in src .punk .punk/host .punk/host/src .punk/host/tests; do
        [ -d "$path" ] && [ ! -L "$path" ] || die "$path must be a real directory"
    done
    for path in punk.toml .punk/scaffold.lock .punk/host/Cargo.lock \
        $host_files src/Main.punk src/schema.sql src/mongo.json src/capabilities.json \
        .punk/capabilities.json; do
        [ ! -L "$path" ] || die "$path is a symlink"
        [ ! -e "$path" ] || [ -f "$path" ] || die "$path is not a regular file"
    done
}
check_paths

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
    [ -f "$3" ] || return 1
    if [ ! -f "$tmp/backup/.punk/scaffold.lock" ]; then
        cmp -s "$2" "$3"
        return
    fi
    expected=$(awk -v path="$1" '$2 == path && length($1) == 64 { print $1 }' "$tmp/backup/.punk/scaffold.lock")
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum < "$3") || return 1
    else
        actual=$(shasum -a 256 < "$3") || return 1
    fi
    [ "$expected" = "${actual%% *}" ]
}

# Keep exact originals for revalidation and rollback. The plan contains only
# fixed paths, so each word is one independent file replacement.
save_original() {
    if [ -f "$1" ]; then
        mkdir -p "$tmp/backup/$(dirname "$1")"
        cp -p "$1" "$tmp/backup/$1"
    fi
}
save_original punk.toml
save_original .punk/scaffold.lock
save_original .punk/host/Cargo.lock
save_original src/capabilities.json
save_original .punk/capabilities.json
show_diff punk.toml "$tmp/original/punk.toml" "$tmp/updated/punk.toml"
edited=no
changes=
for path in $host_files; do
    before=$tmp/original/$path
    after=$tmp/updated/$path
    [ -f "$before" ] || before=/dev/null
    [ -f "$after" ] || after=/dev/null
    cmp -s "$before" "$after" && continue
    save_original "$path"
    if [ "$before" = /dev/null ]; then
        [ ! -e "$path" ] || edited=yes
    elif matches_scaffold "$path" "$before" "$tmp/backup/$path"; then
        before=$tmp/backup/$path
    else
        edited=yes
    fi
    changes="$changes $path"
    show_diff "$path" "$before" "$after"
done

case "$database" in
    postgres) schema=src/schema.sql ;;
    mongo) schema=src/mongo.json ;;
esac
show_diff "$schema" /dev/null "$tmp/updated/$schema"
[ "$edited" = no ] || die "the local scaffold differs from this version. See the manual database setup guide."
printf '%s\n' "Database setup instructions: see the punk server guide for $database. README.md is preserved." >&2
if [ -f "$tmp/backup/.punk/host/Cargo.lock" ] && [ ! -f .punk/host/.cargo/punk-vendor-version ]; then
    printf '%s\n' "Cargo will re-resolve .punk/host/Cargo.lock with the new host dependencies." >&2
fi
[ "$mode" != --dry-run ] || exit 0
if [ "$mode" != --yes ]; then
    [ -t 0 ] || die "confirmation requires a terminal or --yes"
    printf 'Apply these changes? [y/N] ' >&2
    read -r reply || exit 1
    case "$reply" in
        y | Y | yes | YES) ;;
        *) die "database upgrade declined" ;;
    esac
fi

cp -p "$tmp/backup/punk.toml" "$tmp/updated/punk.toml"
cat "$here/server/$database.toml" >> "$tmp/updated/punk.toml"
# src/capabilities.json is the old place (ADR 0029): --schema deletes it.
changes="$changes $schema .punk/capabilities.json src/capabilities.json .punk/scaffold.lock punk.toml"

# Generate metadata against the real source and the staged manifest. Keep
# the compiler's writes in a scratch project until all checks pass.
cp "$tmp/updated/$schema" "$tmp/initial-schema"
special=$(find src ! -type d ! -type f -print)
[ -z "$special" ] || die "src contains a symlink or a special file; see the manual database setup guide"
cp -RP src "$tmp/source-original"
rm -r "$tmp/updated/src"
cp -RP "$tmp/source-original" "$tmp/updated/src"
cp "$tmp/initial-schema" "$tmp/updated/$schema"
(cd "$tmp/updated" && "$compiler" check --schema src/Main.punk) ||
    die "the compiler could not regenerate the database metadata"
[ -f "$tmp/updated/.punk/capabilities.json" ] ||
    die "the compiler did not produce a capability report"

# Resolve the existing lock against the staged host before editing the project.
# Keep existing compatible dependency versions where Cargo can reuse them.
if [ -f .punk/host/.cargo/punk-vendor-version ]; then
    # The release vendors the destination scaffold lock as well as its sources.
    (cd "$tmp/updated/.punk/host" && cargo metadata --locked --offline --format-version 1 >/dev/null) ||
        die "Cargo could not verify the new offline host dependencies"
    changes="$changes .punk/host/Cargo.lock"
elif [ -f "$tmp/backup/.punk/host/Cargo.lock" ]; then
    cp -p "$tmp/backup/.punk/host/Cargo.lock" "$tmp/updated/.punk/host/Cargo.lock"
    (cd "$tmp/updated/.punk/host" && cargo update --workspace) ||
        die "Cargo could not resolve the new host dependencies"
    changes="$changes .punk/host/Cargo.lock"
else
    [ ! -e .punk/host/Cargo.lock ] || die ".punk/host/Cargo.lock appeared while planning"
fi

# Check again after the prompt. Refuse a plan that changed before any write.
check_paths
for path in src/schema.sql src/mongo.json; do
    [ ! -e "$path" ] || die "$path appeared while planning"
done
diff -qr src "$tmp/source-original" >/dev/null || die "project sources changed while planning"
for path in $changes; do
    if [ -f "$tmp/backup/$path" ]; then
        cmp -s "$tmp/backup/$path" "$path" || die "$path changed while planning"
    else
        [ ! -e "$path" ] || die "$path appeared while planning"
    fi
done

replace() {
    source_file=$1
    destination=$2
    if [ ! -f "$source_file" ]; then
        rm -f "$destination"
        return
    fi
    staged=$(mktemp "$destination.punk-add.XXXXXX") || return 1
    if cp -p "$source_file" "$staged" && mv -f "$staged" "$destination"; then
        return 0
    fi
    rm -f "$staged"
    return 1
}

applied=
for path in $changes; do
    if replace "$tmp/updated/$path" "$path"; then
        applied="$path $applied"
    else
        for previous in $applied; do
            replace "$tmp/backup/$previous" "$previous" ||
                printf 'punk add db: could not restore %s\n' "$previous" >&2
        done
        die "could not apply $path"
    fi
done
printf 'Added %s wiring and regenerated the project metadata. Review the generated files.\n' "$database"
if [ "$database" = mongo ] && [ -f "$tmp/backup/.punk/host/unikernel.sh" ] &&
    [ ! -f "$tmp/updated/.punk/host/unikernel.sh" ]; then
    printf '%s\n' 'The Mongo scaffold has no Hermit wiring yet. Removed .punk/host/unikernel.sh.'
fi
