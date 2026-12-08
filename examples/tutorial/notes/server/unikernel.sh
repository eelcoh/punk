#!/bin/sh
# Builds the server as a Hermit unikernel and boots it in QEMU: the app, its
# server and a small kernel in one image of a few MB, with no operating system
# around it. See src/hermit.rs.
#
#     sh unikernel.sh
#
# Needs QEMU (on a Mac: brew install qemu). The first time it adds Rust's
# standard library for Hermit to the Rust of rust-toolchain.toml.
#
# The database: DATABASE_URL and DATABASE_OWNER_URL, as for `cargo run`.
# Without them it is Postgres on this computer, which the VM reaches at
# 10.0.2.2. The app's own settings (SETTINGS in src/lib.rs, API_KEY) go to
# the VM as they are set here. The server is on http://localhost:$PORT
# (8080). Ctrl-C stops it.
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
url=${DATABASE_URL:-postgres://notes_app@10.0.2.2/notes?sslmode=disable}
owner_url=${DATABASE_OWNER_URL:-postgres://$(id -un)@10.0.2.2/notes?sslmode=disable}

# The app's settings that are set here, as `env=NAME=value` for the kernel's
# command line (so a value can't have spaces). Custom CA certificates
# (DATABASE_CA or ca.pem) are embedded at build time by build.rs instead, since
# hermit-loader's 4 KiB bootstrap allocator caps `-append` below typical CA sizes.
settings=""
names=$(tr '\n' ' ' < src/lib.rs | sed -n 's/.*pub const SETTINGS: &\[&str\] = &\[\([^]]*\)\];.*/\1/p' | tr -d '",')
for name in $names; do
    if value=$(printenv "$name"); then settings="$settings env=$name=$value"; fi
done

command -v qemu-system-x86_64 > /dev/null || {
    echo "unikernel.sh: QEMU is not installed (on a Mac: brew install qemu)" >&2
    exit 1
}

loader="$target_dir/hermit-loader-x86_64-$loader_version"
binary="${HERMIT_BINARY:-$target_dir/$target/release/notes}"
if [ "${HERMIT_SKIP_BUILD:-0}" != 1 ]; then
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

    CARGO_TARGET_DIR="$target_dir" cargo build --release --target "$target"

    [ -f "$loader" ] || curl -sSfL -o "$loader" \
        "https://github.com/hermit-os/loader/releases/download/$loader_version/hermit-loader-x86_64"
fi

# Linux with KVM runs the VM at full speed; elsewhere QEMU emulates x86-64,
# which is slower but works the same (also on a Mac with Apple silicon).
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"

echo "notes as a unikernel: http://localhost:$port (Ctrl-C stops it)"
# shellcheck disable=SC2086 # $accel is one option or none
exec qemu-system-x86_64 $accel \
    -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
    -smp 1 -m 256M -display none -serial stdio \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -kernel "$loader" -initrd "$binary" \
    -append "env=DATABASE_URL=$url env=DATABASE_OWNER_URL=$owner_url env=PORT=$port$settings" \
    -netdev "user,id=net0,hostfwd=tcp::$port-:$port" \
    -device virtio-net-pci,netdev=net0,disable-legacy=on
