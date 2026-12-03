#!/bin/sh
# punk new: a new punk-lang app or package, with its agent instructions.
#
#     punk new <cli|server|tui|package> <name> [<folder>]
#
# Makes <folder> (default: <name>) with:
#
#   src/Main.punk         a command-line or terminal app
#   <Name>.punk           a server app
#   main.roc              (package) Roc's header of the package, which
#                         `punk check --schema punk.toml` writes from punk.toml
#   Greeting.punk         (package) a starter module
#   test/PackageTest.punk  (package) an app testing the public API
#   .github/workflows/release.yml  (package) publishes a bundle on a tag
#   punk.toml             (cli, server, tui) the app's platform and what it
#                         may do: the compiler checks the code against it
#                         (rule P501); (package) the modules it exposes
#   schema.sql            (server) the tables, made by `punk check --schema`
#   server/              the Rust crate for a server app
#   .punk/host/          the Rust host for a terminal app
#   AGENTS.md             what an agent needs to know (templates/<kind>)
#   .claude/skills/       the punk skills (skills/), for Claude Code and others
#   Dockerfile            (server) the app as a container image, for a
#                         database that runs elsewhere (.dockerignore too)
#   README.md, .gitignore
#
# and makes it a git repository, when git is there and the folder is not
# already in one.
#
# In an installed punk this is share/punk/new/new.sh, and the crate uses
# the platform of the same version from GitHub (tag v<version>). In the
# punk repository it is tools/new/new.sh, and the crate uses the platform
# in the repository (by path), so you can try a change to it.
set -eu

die() { echo "punk new: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
usage: punk new <kind> <name> [<folder>]

  <kind>      cli     a command-line program (no Rust needed)
              server  an HTTP server with Postgres (needs Rust: rustup.rs)
              tui     a terminal app (needs Rust: rustup.rs)
              package a library with a public API test (no Rust needed)
  <name>      lowercase letters, digits and -, such as notes or my-notes
  <folder>    where to make it (default: <name>)
EOF
}

case "${1:-}" in
    -h | --help | help) usage; exit 0 ;;
esac
[ $# -ge 2 ] && [ $# -le 3 ] || { usage >&2; exit 2; }
kind=$1 app=$2 folder=${3:-$2}

case "$kind" in
    cli | server | tui | package) ;;
    *) die "unknown kind \"$kind\": give cli, server, tui or package" ;;
esac
case "$app" in
    [a-z]*) ;;
    *) die "the name \"$app\" must start with a lowercase letter" ;;
esac
case "$app" in
    *[!a-z0-9-]*) die "the name \"$app\" may only have lowercase letters, digits and -" ;;
esac
[ ! -e "$folder" ] || die "$folder is already there"

# my-notes: the module MyNotes (MyNotes.punk), the Rust crate my_notes.
Name=$(printf '%s\n' "$app" | awk -F- '{ for (i = 1; i <= NF; i++) printf "%s%s", toupper(substr($i, 1, 1)), substr($i, 2) } END { print "" }')
crate=$(printf '%s\n' "$app" | tr - _)

here=$(cd "$(dirname "$0")" && pwd)
if [ -f "$here/../../build.zig" ]; then
    # The punk repository.
    root=$(cd "$here/../.." && pwd)
    share=$root
    ambit_rev=$(sed -n 's/^ambit-caps = .*rev = "\([0-9a-f]*\)".*/\1/p' "$root/platforms/server/host/Cargo.toml")
    toolchain="$root/platforms/server/host/rust-toolchain.toml"
    punk_dep() { printf 'path = "%s/%s"' "$root" "$1"; }
    # The crate's path dependencies aren't in a container's build: its
    # Dockerfile needs a release (or PUNK_ARCHIVE and a crate on git).
    version=$(git -C "$root" describe --tags --abbrev=0 2>/dev/null || echo v0.0.0)
    hash_stream() {
        if command -v sha256sum > /dev/null 2>&1; then
            sha256sum | awk '{ print $1 }'
        else
            shasum -a 256 | awk '{ print $1 }'
        fi
    }
    install_sha256=$( (git -C "$root" show "$version:install.sh" 2>/dev/null || cat "$root/install.sh") | hash_stream )
else
    # An installed punk: <prefix>/share/punk/new/new.sh.
    prefix=$(cd "$here/../../.." && pwd)
    share="$prefix/share/punk"
    version=$(cat "$prefix/VERSION")
    ambit_rev=$(cat "$here/ambit-rev")
    toolchain="$here/rust-toolchain.toml"
    install_sha256=$(cat "$here/install-sha256" 2>/dev/null || true)
    if [ -z "$install_sha256" ]; then
        echo "punk new: warning: $here/install-sha256 is missing; set PUNK_INSTALL_SHA256 before building Dockerfile" >&2
    fi
    punk_dep() { printf 'git = "https://github.com/eelcoh/punk", tag = "%s"' "$version"; }
fi
[ -n "$ambit_rev" ] || die "can't tell which ambit the platforms use"
rust=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$toolchain")
[ -n "$rust" ] || die "can't tell which Rust the platforms use"
ambit="git = \"https://github.com/eelcoh/ambit\", rev = \"$ambit_rev\""

host_dir=$kind
project_from_host=..
project_entry=$Name.punk
if [ "$kind" = tui ]; then
    host_dir=.punk/host
    project_from_host=../..
    project_entry=src/Main.punk
fi

# Copies a template, filling in the names.
fill() {
    mkdir -p "$(dirname "$2")"
    sed -e "s|@App@|$Name|g" \
        -e "s|@app@|$app|g" \
        -e "s|@crate@|$crate|g" \
        -e "s|@ambit@|$ambit|g" \
        -e "s|@punk:platforms/server/host@|$(punk_dep platforms/server/host)|g" \
        -e "s|@punk:platforms/server/postgres@|$(punk_dep platforms/server/postgres)|g" \
        -e "s|@punk:platforms/tui/host@|$(punk_dep platforms/tui/host)|g" \
        -e "s|@punk:platforms/server/hermit/vendor/ring@|$(punk_dep platforms/server/hermit/vendor/ring)|g" \
        -e "s|@punk:platforms/server/hermit/vendor/socket2@|$(punk_dep platforms/server/hermit/vendor/socket2)|g" \
        -e "s|@punk:platforms/server/hermit/vendor/tokio@|$(punk_dep platforms/server/hermit/vendor/tokio)|g" \
        -e "s|@punk:platforms/server/hermit/vendor/whoami@|$(punk_dep platforms/server/hermit/vendor/whoami)|g" \
        -e "s|@platform@|$kind|g" \
        -e "s|@project-from-host@|$project_from_host|g" \
        -e "s|@project-entry@|$project_entry|g" \
        -e "s|@rust@|$rust|g" \
        -e "s|@version@|$version|g" \
        -e "s|@install_sha256@|$install_sha256|g" \
        -e "s|App\.punk|$Name.punk|g" \
        "$1" > "$2"
}

mkdir -p "$folder"
if [ "$kind" = package ]; then
    mkdir -p "$folder/test"
    cp "$here/package/main.roc" "$here/package/Greeting.punk" "$folder/"
    fill "$here/package/punk.toml" "$folder/punk.toml"
    cp "$here/package/test/PackageTest.punk" "$folder/test/"
    mkdir -p "$folder/.github/workflows"
    fill "$here/package/release.yml" "$folder/.github/workflows/release.yml"
elif [ "$kind" = cli ] || [ "$kind" = tui ]; then
    fill "$here/$kind/App.punk" "$folder/src/Main.punk"
    fill "$here/$kind/punk.toml" "$folder/punk.toml"
else
    fill "$here/$kind/App.punk" "$folder/$Name.punk"
    fill "$here/$kind/punk.toml" "$folder/punk.toml"
fi
fill "$share/templates/$kind/AGENTS.md" "$folder/AGENTS.md"
if [ "$kind" = server ]; then
    cp "$here/server/schema.sql" "$folder/schema.sql"
    fill "$here/server/capabilities.json" "$folder/capabilities.json"
    fill "$here/server/Dockerfile" "$folder/Dockerfile"
    cp "$here/server/dockerignore" "$folder/.dockerignore"
fi
if [ "$kind" = server ] || [ "$kind" = tui ]; then
    crate_dir="$folder/$host_dir"
    # Cargo.toml.in: a template named Cargo.toml would be read by cargo as a
    # package when an app depends on this repository.
    (cd "$here/$kind/$kind" && find . -type f) | while read -r f; do
        fill "$here/$kind/$kind/$f" "$crate_dir/${f%.in}"
    done
    fill "$here/build.rs" "$crate_dir/build.rs"
    cp "$toolchain" "$crate_dir/rust-toolchain.toml"
    # The names change the length of lines: let rustfmt lay them out.
    if command -v cargo > /dev/null; then
        (cd "$crate_dir" && cargo fmt > /dev/null 2>&1) || true
    fi
fi
mkdir -p "$folder/.claude/skills"
# Without the trailing /: BSD cp (macOS) copies a dir/ as its contents.
for skill in "$share"/skills/*/; do
    cp -R "${skill%/}" "$folder/.claude/skills/"
done
fill "$here/$kind/README.md" "$folder/README.md"
cat > "$folder/.gitignore" <<'EOF'
target/
EOF
if [ "$kind" = cli ] || [ "$kind" = tui ]; then
    printf '/build/\n' >> "$folder/.gitignore"
fi

if command -v git > /dev/null && ! (cd "$folder" && git rev-parse --is-inside-work-tree > /dev/null 2>&1); then
    (cd "$folder" && git init -q && git add -A)
    made_git=" (a git repository, files added)"
else
    made_git=""
fi

case "$kind" in
    package) echo "made $folder$made_git, a punk package:" ;;
    *) echo "made $folder$made_git, a $kind app:" ;;
esac
case "$kind" in
    cli | tui) echo "    cd $folder && punk run" ;;
    server) echo "    cd $folder/server && cargo run      # see README.md for the database" ;;
    package) echo "    cd $folder && punk test test/PackageTest.punk" ;;
esac
