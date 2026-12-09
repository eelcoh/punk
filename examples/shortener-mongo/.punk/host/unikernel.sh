#!/bin/sh
# Build the Mongo shortener as a Hermit unikernel and boot it in QEMU.
# MONGO_URL must be reachable from the VM. Its host is at 10.0.2.2.
set -eu
target_dir=target
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) target_dir="$CARGO_TARGET_DIR" ;;
        *) target_dir="$PWD/$CARGO_TARGET_DIR" ;;
    esac
fi
cd "$(dirname "$0")"

target=x86_64-unknown-hermit
rust=1.97.1
loader_version=v0.5.6 # the loader for kernel 0.13.2 (v0.5.7 isn't)
port=${PORT:-8080}
url=${MONGO_URL:?set MONGO_URL to the Mongo replica set as seen from QEMU}
database=${MONGO_DATABASE:-shortener}
base_url=${BASE_URL:-http://localhost:$port}

command -v qemu-system-x86_64 > /dev/null || {
    echo "unikernel.sh: QEMU is not installed (on a Mac: brew install qemu)" >&2
    exit 1
}

rustup toolchain list | grep -q "^$rust-" || rustup toolchain install "$rust" --profile minimal
sysroot=$(rustup run "$rust" rustc --print sysroot)
if [ ! -d "$sysroot/lib/rustlib/$target" ]; then
    echo "Adding Rust's standard library for Hermit to Rust $rust ..."
    std=rust-std-$rust-$target
    tmp=$(mktemp -d)
    curl -sSfL -o "$tmp/$std.tar.gz" \
        "https://github.com/hermit-os/rust-std-hermit/releases/download/$rust/$std.tar.gz"
    tar xzf "$tmp/$std.tar.gz" -C "$tmp"
    (cd "$tmp" && rustup run "$rust" "./$std/install.sh" > /dev/null)
    rm -rf "$tmp"
fi

CARGO_TARGET_DIR="$target_dir" cargo build --locked --release --target "$target"

loader="$target_dir/hermit-loader-x86_64-$loader_version"
[ -f "$loader" ] || curl -sSfL -o "$loader" \
    "https://github.com/hermit-os/loader/releases/download/$loader_version/hermit-loader-x86_64"

# Linux with KVM runs the VM at full speed; elsewhere QEMU emulates x86-64,
# which is slower but works the same (also on a Mac with Apple silicon).
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"

echo "Mongo shortener as a unikernel: http://localhost:$port (Ctrl-C stops it)"
# shellcheck disable=SC2086 # $accel is one option or none
exec qemu-system-x86_64 $accel \
    -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
    -smp 1 -m 256M -display none -serial stdio \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -kernel "$loader" -initrd "$target_dir/$target/release/punk-shortener-mongo" \
    -append "env=MONGO_URL=$url env=MONGO_DATABASE=$database env=PORT=$port env=BASE_URL=$base_url" \
    -netdev "user,id=net0,hostfwd=tcp::$port-:$port" \
    -device virtio-net-pci,netdev=net0,disable-legacy=on
