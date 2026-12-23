#!/bin/sh
# Builds the text platform's host: one relocatable wasm object that Roc's
# wasm32 linker links with the app, as platforms/text/targets/wasm32/host.wasm
# (ADR 0007, amendment "a text module platform"). Run from anywhere; it uses
# the Rust of this folder's rust-toolchain.toml.
set -eu
cd "$(dirname "$0")"
target_dir=target
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) target_dir="$CARGO_TARGET_DIR" ;;
        *) target_dir="$OLDPWD/$CARGO_TARGET_DIR" ;;
    esac
fi
if command -v rustup > /dev/null; then rustup target add wasm32-unknown-unknown > /dev/null; fi
mkdir -p ../targets/wasm32
# --emit=obj: a relocatable object, not a finished module; PIC, so Roc's
# linker can place it.
CARGO_TARGET_DIR="$target_dir" cargo rustc --quiet --release --locked --lib --target wasm32-unknown-unknown -- \
    --emit=obj="$PWD/../targets/wasm32/host.wasm" -C relocation-model=pic
