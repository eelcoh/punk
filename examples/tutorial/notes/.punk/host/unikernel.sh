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
#
# Kernel and loader logs default to Warn so bootargs / boot_info (which carry
# database passwords and secrets on QEMU's -append line) are not written to the
# serial console. Set HERMIT_LOG_LEVEL_FILTER=Info (or Debug/Trace) to restore
# verbose kernel and loader logs while debugging (this prints -append values).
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
# Hermit download pins (kept in sync by test/new.sh).
loader_version=v0.5.6 # compatible with kernel 0.13.2
loader_commit=f9ae41b253ab3418ae0080bdf5276cbdff9492ac
loader_sha256=bd90ae8efc2a0c9ddea735e5ae778ea870da9f4dde798e290c4bc039351b1379
std_rust=1.97.1
std_sha256=afcb01b0218fd2555585e87df3d3fb31f02bf127913811e50d24cdcd6d778e20

download_verified() {
    curl -sSfL -o "$1" "$2" || return 1
    if command -v sha256sum > /dev/null 2>&1; then
        digest=$(sha256sum < "$1") || return 1
    else
        digest=$(shasum -a 256 < "$1") || return 1
    fi
    if [ "${digest%% *}" != "$3" ]; then
        echo "unikernel.sh: SHA-256 mismatch for $2" >&2
        return 1
    fi
}
# End Hermit download pins.
port=${PORT:-8080}
url=${DATABASE_URL:-postgres://notes_app@10.0.2.2/notes?sslmode=disable}
owner_url=${DATABASE_OWNER_URL:-postgres://$(id -un)@10.0.2.2/notes?sslmode=disable}

log_level=${HERMIT_LOG_LEVEL_FILTER:-Warn}
log_level_lower=$(printf '%s' "$log_level" | tr '[:upper:]' '[:lower:]')
case "$log_level_lower" in
    off) loader_log=error ;;
    error|warn|info|debug|trace) loader_log=$log_level_lower ;;
    *)
        echo "unikernel.sh: invalid HERMIT_LOG_LEVEL_FILTER '$log_level' (expected Off, Error, Warn, Info, Debug, or Trace)" >&2
        exit 1
        ;;
esac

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

loader="$target_dir/hermit-loader-x86_64-$loader_commit-$loader_log"
binary="${HERMIT_BINARY:-$target_dir/$target/release/notes}"
if [ "${HERMIT_SKIP_BUILD:-0}" != 1 ]; then
    rustup toolchain list | grep -q "^$rust-" || rustup toolchain install "$rust" --profile minimal
    sysroot=$(rustup run "$rust" rustc --print sysroot)
    if [ ! -d "$sysroot/lib/rustlib/$target" ]; then
        echo "Adding Rust's standard library for Hermit to Rust $rust ..."
        std=rust-std-$rust-$target
        if [ "$rust" != "$std_rust" ]; then
            echo "unikernel.sh: no pinned Hermit standard library for Rust $rust" >&2
            exit 1
        fi
        (
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            download_verified "$tmp/$std.tar.gz" \
                "https://github.com/hermit-os/rust-std-hermit/releases/download/$std_rust/$std.tar.gz" "$std_sha256"
            tar xzf "$tmp/$std.tar.gz" -C "$tmp"
            cd "$tmp"
            rustup run "$rust" "./$std/install.sh" > /dev/null
        )
    fi

    # Build hermit-loader from the pinned source with LOADER_LOG=$loader_log: the
    # prebuilt release binary uses LOADER_LOG=Info, which dumps Multiboot
    # command_line (including -append secrets) to the serial console.
    if [ ! -f "$loader" ]; then
        echo "Building hermit-loader $loader_version (LOADER_LOG=$loader_log) ..."
        rustup target list --toolchain "$rust" --installed | grep -qx x86_64-unknown-none \
            || rustup target add --toolchain "$rust" x86_64-unknown-none
        host_triple=$(rustup run "$rust" rustc -vV | sed -n 's/^host: //p')
        objcopy="$sysroot/lib/rustlib/$host_triple/bin/llvm-objcopy"
        [ -x "$objcopy" ] || rustup component add --toolchain "$rust" llvm-tools-preview
        (
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            download_verified "$tmp/loader.tar.gz" \
                "https://github.com/hermit-os/loader/archive/$loader_commit.tar.gz" "$loader_sha256"
            tar xzf "$tmp/loader.tar.gz" -C "$tmp"
            (
                cd "$tmp/loader-$loader_commit"
                LOADER_LOG="$loader_log" CARGO_TARGET_DIR="$tmp/target" \
                    RUSTFLAGS="-Clink-arg=-Tsrc/arch/x86_64/link.ld -Crelocation-model=static" \
                    rustup run "$rust" cargo build --locked --release --target x86_64-unknown-none
            )
            "$objcopy" --output-target elf32-i386 \
                "$tmp/target/x86_64-unknown-none/release/hermit-loader" "$tmp/hermit-loader"
            mkdir -p "$(dirname "$loader")"
            mv "$tmp/hermit-loader" "$loader"
        )
    fi

    CARGO_TARGET_DIR="$target_dir" HERMIT_LOG_LEVEL_FILTER="$log_level" \
        cargo build --release --target "$target"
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
