#!/bin/sh
# Print the ambit revision used by both repository and release scaffolds.
set -eu
sed -n 's/^ambit-caps = .*rev = "\([0-9a-f]*\)".*/\1/p' "$1/platforms/server/host/Cargo.toml"
