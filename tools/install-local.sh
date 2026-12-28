#!/bin/sh
# Builds the punk that is checked out here and installs it as your `punk`, next
# to the versions you have:
#
#     sh tools/install-local.sh             # quick to build
#     sh tools/install-local.sh --release   # slower to build, a faster compiler
#
# It needs the Zig of build.zig.zon, Rust and a C compiler. PUNK_HOME and
# PUNK_BIN_DIR say where it goes, as for install.sh.
#
# To install a published release, use install.sh.
set -eu

die() { printf 'install-local.sh: %s\n' "$*" >&2; exit 1; }

optimize=Debug
case "$#:${1:-}" in
    0:) ;;
    1:--release) optimize=ReleaseSafe ;;
    1:-h | 1:--help) sed -n '2,/^set /{/^#/s/^# \{0,1\}//p;}' "$0"; exit 0 ;;
    *) die "usage: sh tools/install-local.sh [--release]" ;;
esac

cd "$(dirname "$0")/.."

# A new shell in a container often doesn't have rustup's folder on its PATH.
cargo_bin=${CARGO_HOME:-"$HOME/.cargo"}/bin
if ! command -v cargo > /dev/null && [ -x "$cargo_bin/cargo" ]; then
    PATH=$cargo_bin:$PATH
    export PATH
fi
# Before the build, which would find out about some of these only at its end.
for tool in git zig cargo rustc cc; do
    command -v "$tool" > /dev/null || die "needs $tool, and it is not on PATH (see 'Toolchains by role' in README.md)"
done

# v0.0.0- says that it isn't a release; the compiler and `punk new` know that.
branch=$(git branch --show-current | tr -c 'a-zA-Z0-9\n' '-' | cut -c1-32)
version="v0.0.0-${branch:-detached}.$(git rev-parse --short=8 HEAD)"
if [ -n "$(git status --porcelain)" ]; then
    version=$version.changed
fi
# The archive has the server and tui hosts as they are in the commit.
if [ -n "$(git status --porcelain platforms/server platforms/tui platforms/ui)" ]; then
    echo "install-local.sh: warning: changes under platforms/ that you haven't committed are not in the hosts of new apps" >&2
fi

home=${PUNK_HOME:-"$HOME/.punk"}
previous=$(readlink "$home/current" 2> /dev/null || true)

zig build "-Doptimize=$optimize"
sh test/setup.sh
# Without an archive install.sh would download a release.
packed=$(sh tools/release/package.sh "$version")
archive=$(printf '%s\n' "$packed" | tail -n 1)
[ -f "$archive" ] || die "package.sh made no archive"
# Unpacked it is some 800 MB, more than /tmp has on some computers.
unpack=$(mktemp -d "$PWD/dist/unpack.XXXXXX")
trap 'rm -rf "$unpack" "$archive"' EXIT
trap 'exit 1' HUP INT TERM
TMPDIR=$unpack PUNK_ARCHIVE=$archive sh install.sh

if [ -n "$previous" ] && [ "$previous" != "versions/$version" ]; then
    printf '\nTo go back to %s:\n\n    ln -sfn "%s" "%s/current"\n\n' "${previous##*/}" "$previous" "$home"
fi
echo "To remove this one, once another is current: rm -r \"$home/versions/$version\""
