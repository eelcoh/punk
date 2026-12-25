#!/bin/sh
# Builds the hosts of the platforms the punk examples use and puts them
# where `roc` looks for them, for this computer:
#
# - platforms/cli: punk's own platform. Its host is Rust, on ambit
#   (platforms/cli/host), built with cargo.
# - platforms/text: a text module as WebAssembly. Its host is Rust, no_std
#   (platforms/text/host), built for wasm32 by its build.sh.
# - platforms/browser: an Element app in a web page (ADR 0027). Its host
#   is Rust, no_std (platforms/browser/host), built for wasm32 the same way.
#
# Run from the repo root:
#
#     sh test/setup.sh
#
set -e

# The compiler needs exactly this Zig (see build.zig.zon); another version
# fails with errors such as "invalid builtin function: '@backingInt'".
want=$(sed -n 's/.*minimum_zig_version = "\(.*\)".*/\1/p' build.zig.zon)
have=$(zig version 2>/dev/null || echo none)
if [ "$have" != "$want" ]; then
    echo "punk needs Zig $want, but 'zig' here is $have ($(command -v zig || echo 'not found'))."
    echo "See 'Zig' in src/punk/README.md."
    exit 1
fi
if ! command -v cargo > /dev/null; then
    echo "punk's cli platform needs Rust (cargo), see https://rustup.rs."
    echo "platforms/cli/host/rust-toolchain.toml says which version."
    exit 1
fi

# This computer, as roc names it, and as Rust names it.
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) target=x64musl; triple=x86_64-unknown-linux-musl ;;
    Linux-aarch64 | Linux-arm64) target=arm64musl; triple=aarch64-unknown-linux-musl ;;
    Darwin-x86_64) target=x64mac; triple=x86_64-apple-darwin ;;
    Darwin-arm64) target=arm64mac; triple=aarch64-apple-darwin ;;
    *) echo "punk's platforms don't run on $(uname -s) $(uname -m) yet."; exit 1 ;;
esac

# punk's cli platform (Rust, on ambit). Built from its own folder, so that
# rustup uses the Rust of its rust-toolchain.toml. On Linux the program is
# static, with the C runtime and unwinder that Rust itself ships for musl.
mkdir -p "platforms/cli/targets/$target"
target_dir=target
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) target_dir="$CARGO_TARGET_DIR" ;;
        *) target_dir="$PWD/$CARGO_TARGET_DIR" ;;
    esac
fi
(
    cd platforms/cli/host
    if command -v rustup > /dev/null; then rustup target add "$triple" > /dev/null; fi
    CARGO_TARGET_DIR="$target_dir" cargo build --release --locked --target "$triple"
    cp "$target_dir/$triple/release/libpunk_cli_host.a" "../targets/$target/libhost.a"
    case $target in
        *musl)
            musl="$(rustc --print sysroot)/lib/rustlib/$triple/lib/self-contained"
            cp "$musl/rcrt1.o" "$musl/libc.a" "$musl/libunwind.a" "../targets/$target/"
            ;;
    esac
)
echo "cli platform ready for $target"

# punk's text platform (ADR 0007): a Rust no_std host for wasm32, the same
# on every computer.
sh platforms/text/host/build.sh
echo "text platform ready for wasm32"

# punk's browser platform (ADR 0027): the same kind of host.
sh platforms/browser/host/build.sh
echo "browser platform ready for wasm32"
