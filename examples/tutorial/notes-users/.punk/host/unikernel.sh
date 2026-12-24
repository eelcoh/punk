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
# Non-secret settings go on the kernel command line; database credentials and
# the app's settings (SETTINGS in src/lib.rs, JWT_KEY and the rest) are
# delivered once at startup via libexec/punk-secrets
# (`PUNK_SECRETS_URL=http://10.0.2.100/secrets`) over QEMU user-mode `guestfwd`
# backed by a 0600 Unix domain socket (never in argv or ps). Without
# DATABASE_URL/DATABASE_OWNER_URL it uses local Postgres at 10.0.2.2. The server
# is on http://localhost:$PORT (8080). Ctrl-C stops it.
#
# Kernel and loader logs default to Warn. Set HERMIT_LOG_LEVEL_FILTER=Info (or
# Debug/Trace) to restore verbose kernel and loader boot logs while debugging.
set -eu

target_dir=target
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    case "$CARGO_TARGET_DIR" in
        /*) target_dir="$CARGO_TARGET_DIR" ;;
        *) target_dir="$PWD/$CARGO_TARGET_DIR" ;;
    esac
fi
case "${PUNK:-}" in
    "" | /*) ;;
    */*)
        if resolved_dir=$(cd "$(dirname "$PUNK")" 2>/dev/null && pwd -P); then
            PUNK="$resolved_dir/$(basename "$PUNK")"
        fi
        ;;
esac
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

emit_kv() {
    printf '%s=%s\000' "$1" "$2"
}

emit_env_var() {
    var_name=$1
    case "$var_name" in
        '' | [0-9]* | *[!A-Za-z0-9_]*)
            echo "unikernel.sh: invalid environment variable name '$var_name'" >&2
            return 1 ;;
    esac
    eval "is_set=\${$var_name+yes}"
    if [ "$is_set" = yes ]; then
        eval "emit_kv \"\$var_name\" \"\$$var_name\""
    fi
}

settings_names=$(tr '\n' ' ' < src/lib.rs | sed -n 's/.*pub const SETTINGS: &\[&str\] = &\[\([^]]*\)\];.*/\1/p' | tr -d '",')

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
    # command_line to the serial console.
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

    CARGO_TARGET_DIR="$target_dir" HERMIT_LOG_LEVEL_FILTER="$log_level" cargo build --release --target "$target"
fi

# Linux with KVM runs the VM at full speed; elsewhere QEMU emulates x86-64,
# which is slower but works the same (also on a Mac with Apple silicon).
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"

find_punk_secrets() {
    if [ -n "${PUNK_SECRETS:-}" ] && [ -x "$PUNK_SECRETS" ]; then
        printf '%s\n' "$PUNK_SECRETS"
        return 0
    fi
    punk_bin=${PUNK:-}
    if [ -z "$punk_bin" ]; then
        punk_bin=$(command -v punk 2>/dev/null || true)
    fi
    if [ -n "$punk_bin" ]; then
        case "$punk_bin" in
            */*)
                while [ -L "$punk_bin" ]; do
                    link=$(readlink "$punk_bin")
                    case "$link" in
                        /*) punk_bin=$link ;;
                        *) punk_bin=$(dirname "$punk_bin")/$link ;;
                    esac
                done
                punk_dir=$(cd "$(dirname "$punk_bin")" && pwd -P)
                if [ -x "$punk_dir/../libexec/punk-secrets" ]; then
                    printf '%s\n' "$punk_dir/../libexec/punk-secrets"
                    return 0
                fi
                if [ -x "$punk_dir/punk-secrets" ]; then
                    printf '%s\n' "$punk_dir/punk-secrets"
                    return 0
                fi
                ;;
        esac
    fi
    for candidate in \
        "../../../../zig-out/libexec/punk-secrets" \
        "../../../../../zig-out/libexec/punk-secrets"
    do
        if [ -x "$candidate" ]; then
            printf '%s/%s\n' "$(cd "$(dirname "$candidate")" && pwd -P)" "$(basename "$candidate")"
            return 0
        fi
    done
    return 1
}

punk_secrets=$(find_punk_secrets) || {
    echo "unikernel.sh: could not find libexec/punk-secrets (install punk-lang, build it with 'zig build', or set PUNK_SECRETS)" >&2
    exit 1
}

make_secret_dir() {
    base=/tmp
    case "${TMPDIR:-}" in
        /*)
            trimmed=${TMPDIR%/}
            if [ "${#trimmed}" -le 70 ] && [ -d "$trimmed" ] && [ -w "$trimmed" ]; then
                case "$trimmed" in
                    *[!A-Za-z0-9_./-]*) ;;
                    *) base=$trimmed ;;
                esac
            fi
            ;;
    esac
    old_umask=$(umask)
    umask 077
    dir=$(mktemp -d "$base/punk-sec.XXXXXX")
    umask "$old_umask"
    chmod 700 "$dir"
    printf '%s\n' "$dir"
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

emit_secrets() {
    emit_kv DATABASE_URL "$url"
    emit_kv DATABASE_OWNER_URL "$owner_url"
    # A client certificate (base64 PEM, as on Linux) goes with its key through the secret
    # channel, never on -append.
    emit_env_var DATABASE_CLIENT_CERT
    emit_env_var DATABASE_CLIENT_KEY
    for name in $settings_names; do
        emit_env_var "$name"
    done
}

qemu_pid=""
secrets_pid=""
secret_dir=""
cleanup() {
    if [ -n "$qemu_pid" ]; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
        qemu_pid=""
    fi
    if [ -n "$secrets_pid" ]; then
        kill "$secrets_pid" 2>/dev/null || true
        wait "$secrets_pid" 2>/dev/null || true
        secrets_pid=""
    fi
    if [ -n "$secret_dir" ]; then
        rm -rf "$secret_dir"
        secret_dir=""
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

secret_dir=$(make_secret_dir)
secret_sock="$secret_dir/s.sock"
ready_flag="$secret_dir/ready"

(
    emit_secrets | exec "$punk_secrets" serve --ready-file "$ready_flag" "$secret_sock"
) &
secrets_pid=$!

tries=0
ready=no
while [ "$tries" -lt 200 ]; do
    if [ -f "$ready_flag" ]; then
        ready=yes
        break
    fi
    if ! kill -0 "$secrets_pid" 2>/dev/null; then
        break
    fi
    tries=$((tries + 1))
    sleep 0.05
done
if [ "$ready" != yes ]; then
    echo "unikernel.sh: failed to start Hermit secret channel" >&2
    exit 1
fi
secrets_pid=$(cat "$ready_flag")

cat > "$secret_dir/bridge" <<EOF
#!/bin/sh
exec $(sh_quote "$punk_secrets") bridge $(sh_quote "$secret_sock")
EOF
chmod 700 "$secret_dir/bridge"

echo "notes as a unikernel: http://localhost:$port (Ctrl-C stops it)"
# shellcheck disable=SC2086 # $accel is one option or none
qemu-system-x86_64 $accel \
    -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
    -smp 1 -m 256M -display none -serial stdio \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -kernel "$loader" -initrd "$binary" \
    -append "env=PORT=$port env=PUNK_SECRETS_URL=http://10.0.2.100/secrets" \
    -netdev "user,id=net0,hostfwd=tcp::$port-:$port,guestfwd=tcp:10.0.2.100:80-cmd:$secret_dir/bridge" \
    -device virtio-net-pci,netdev=net0,disable-legacy=on &
qemu_pid=$!
rc=0
wait "$qemu_pid" || rc=$?
qemu_pid=""
exit "$rc"
