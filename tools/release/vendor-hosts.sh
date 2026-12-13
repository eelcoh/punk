#!/bin/sh
# Materialize the same four locked host graphs used by the scaffold tests.
set -eu

vendor=${1:?usage: sh tools/release/vendor-hosts.sh <vendor-dir>}
mkdir -p "$vendor"
vendor=$(cd "$vendor" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

sh tools/new/new.sh server vendor-http "$work/http" >&2
sh tools/new/new.sh server --db postgres vendor-postgres "$work/postgres" >&2
sh tools/new/new.sh server --db mongo vendor-mongo "$work/mongo" >&2
sh tools/new/new.sh tui vendor-tui "$work/tui" >&2

# Preserve the relative paths between punk's own crates, while excluding
# build outputs and local test data from the archive.
git archive --format=tar HEAD platforms/server platforms/tui platforms/roc-abi > "$work/platforms.tar"
tar -xf "$work/platforms.tar" -C "$vendor"

cd "$work/http/.punk/host"
cargo vendor --locked --versioned-dirs \
    --sync "$work/postgres/.punk/host/Cargo.toml" \
    --sync "$work/mongo/.punk/host/Cargo.toml" \
    --sync "$work/tui/.punk/host/Cargo.toml" \
    "$vendor/crates" > "$work/sources.toml"
# The installation prefix is unknown until the project is generated.
sed 's|^directory = .*|directory = "@vendor-crates@"|' "$work/sources.toml" > "$vendor/sources.toml.in"
