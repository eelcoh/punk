#!/bin/sh
# ADR 0031: real Hermit worker/HTTP export and a stalled receiver. The earlier
# notes Hermit CI step supplies the pinned loader; local runs may set HERMIT_LOADER.
set -eu
root=$(pwd)
rust=$(sed -n 's/^channel = "\(.*\)"/\1/p' platforms/server/host/rust-toolchain.toml)
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/target/ci}"
case "$CARGO_TARGET_DIR" in
    /*) ;;
    *) CARGO_TARGET_DIR="$root/$CARGO_TARGET_DIR" ;;
esac
# Use exactly the production loader pin and warn-level build, never a stale
# cached loader selected by wildcard order.
loader_commit=$(sed -n 's/^loader_commit=\([^ ]*\).*/\1/p' tools/new/server/unikernel.sh)
loader=${HERMIT_LOADER:-}
if [ -z "$loader" ]; then
    for dir in "$root/examples/tutorial/notes/.punk/host/target" "$CARGO_TARGET_DIR"; do
        candidate="$dir/hermit-loader-x86_64-$loader_commit-warn"
        if [ -f "$candidate" ]; then loader=$candidate; break; fi
    done
fi
[ -f "$loader" ] || { echo 'hermit-telemetry: set HERMIT_LOADER to the pinned warn-level loader (or run test/hermit.sh first)' >&2; exit 1; }
secrets=${PUNK_SECRETS:-$root/zig-out/libexec/punk-secrets}
[ -x "$secrets" ] || { echo 'hermit-telemetry: build zig-out/libexec/punk-secrets or set PUNK_SECRETS' >&2; exit 1; }
HERMIT_LOG_LEVEL_FILTER=Warn rustup run "$rust" cargo build --locked --release --target x86_64-unknown-hermit \
    --manifest-path test/telemetry-hermit/Cargo.toml
export HERMIT_LOADER="$loader" PUNK_SECRETS="$secrets"
export PUNK_TELEMETRY_HERMIT_FIXTURE="$CARGO_TARGET_DIR/x86_64-unknown-hermit/release/telemetry-fixture"
sh test/telemetry-collector.sh

sh test/telemetry-generated-hermit.sh
