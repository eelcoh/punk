#!/bin/sh
# Inspect project toolchains without installing anything until setup is confirmed.
set -eu

project=$1
compiler=$2
mode=$3
shift 3
hermit=false
docker=false
yes=false
for option do
    case "$option:$mode" in
        --hermit:*) hermit=true ;;
        --docker:*) docker=true ;;
        --yes:setup) yes=true ;;
        -h:* | --help:*)
            printf 'Usage: punk %s [--hermit] [--docker]' "$mode"
            if [ "$mode" = setup ]; then printf ' [--yes]'; fi
            printf '\n'
            echo "Check the current project's tools. Add --hermit for a VM or --docker for a container."
            exit 0 ;;
        *)
            echo "punk $mode: unknown option $option" >&2
            exit 2 ;;
    esac
done

platform=$("$project" "$compiler" platform-name)
case "$platform" in
    cli | text | browser | package)
        if [ "$hermit" = true ] || [ "$docker" = true ]; then
            echo "punk $mode: Hermit and Docker checks require a server project" >&2
            exit 2
        fi
        echo "OK: $platform projects need only punk."
        exit 0 ;;
    server | tui) ;;
    workspace)
        echo "punk $mode: this is the root of a workspace; run it in the folder of an app" >&2
        exit 2 ;;
    *)
        echo "punk $mode: unsupported project platform $platform" >&2
        exit 2 ;;
esac

host=.punk/host
[ -f "$host/Cargo.toml" ] || host=$platform
toolchain=$host/rust-toolchain.toml
if [ ! -f "$toolchain" ]; then
    echo "punk $mode: missing $toolchain; restore the host's pinned toolchain file" >&2
    exit 1
fi
rust=$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"\([a-zA-Z0-9._-]*\)".*/\1/p' "$toolchain")
case "$rust" in
    '' | *[!a-zA-Z0-9._-]* | [-.]*)
        echo "punk $mode: invalid Rust channel in $toolchain" >&2
        exit 1 ;;
esac
if [ "$hermit" = true ] && [ ! -f "$host/unikernel.sh" ]; then
    echo "punk $mode: this project has no Hermit launcher" >&2
    exit 2
fi
if [ "$docker" = true ] && [ ! -f Dockerfile ]; then
    echo "punk $mode: this project has no Dockerfile" >&2
    exit 2
fi

actions=""
manual=false
fix() {
    action=$1
    shift
    echo "Missing: $*"
    actions="$actions $action"
}

bootstrap='https://sh.rustup.rs'
if ! command -v rustup > /dev/null 2>&1; then
    fix rustup "rustup. Fix: curl -fsSL $bootstrap | sh -s -- -y --profile minimal --default-toolchain none"
    fix rust "Rust $rust (pinned in $toolchain). Fix: rustup toolchain install $rust --profile default"
elif ! pinned_cargo=$(RUSTUP_AUTO_INSTALL=0 rustup run "$rust" cargo --version 2>/dev/null); then
    fix rust "Rust $rust (pinned in $toolchain). Fix: rustup toolchain install $rust --profile default"
else
    active_cargo=$(cd "$host" && RUSTUP_AUTO_INSTALL=0 cargo --version 2>/dev/null || true)
    if [ "$active_cargo" = "$pinned_cargo" ]; then
        echo "OK: Rust $rust (pinned in $toolchain)."
    elif [ -n "${RUSTUP_TOOLCHAIN:-}" ]; then
        echo "Mismatch: the host is not using Rust $rust. Fix: unset RUSTUP_TOOLCHAIN"
        manual=true
    elif [ -z "$active_cargo" ]; then
        echo 'Mismatch: cargo is unavailable in the current shell. Fix: . "${CARGO_HOME:-$HOME/.cargo}/env"'
        manual=true
    else
        echo "Mismatch: the host is not using Rust $rust. Fix: rustup override set --path $host $rust"
        actions="$actions override"
    fi
fi

if [ "$hermit" = true ]; then
    sysroot=$(RUSTUP_AUTO_INSTALL=0 rustup run "$rust" rustc --print sysroot 2>/dev/null || true)
    if [ -n "$sysroot" ] && [ -d "$sysroot/lib/rustlib/x86_64-unknown-hermit/lib" ]; then
        echo "OK: Hermit Rust standard library."
    else
        launcher=$(cd "$(dirname "$0")" && pwd)/server/unikernel.sh
        launcher_quoted=$(printf '%s' "$launcher" | sed "s/'/'\\\''/g")
        fix hermit_std "Hermit Rust standard library. Fix: sh '$launcher_quoted' --install-std $rust"
    fi
fi

# Offer package-manager fixes where the command is known. Other systems use
# the tool's own installation instructions.
package_manager() {
    case "$(uname -s)" in
        Darwin) command -v brew > /dev/null 2>&1 && echo brew ;;
        Linux) command -v apt-get > /dev/null 2>&1 && echo apt ;;
    esac
}
manager=$(package_manager || true)
if [ "$hermit" = true ]; then
    if command -v qemu-system-x86_64 > /dev/null 2>&1; then
        echo "OK: QEMU."
    else
        case "$manager" in
            brew) fix qemu "QEMU. Fix: brew install qemu" ;;
            apt) fix qemu "QEMU. Fix: sudo apt-get install -y qemu-system-x86" ;;
            *) echo "Missing: QEMU. Install with your package manager: https://www.qemu.org/download/"; manual=true ;;
        esac
    fi
fi
if [ "$docker" = true ]; then
    if command -v docker > /dev/null 2>&1; then
        echo "OK: Docker."
    else
        case "$manager" in
            brew) fix docker "Docker. Fix: brew install --cask docker" ;;
            apt) fix docker "Docker. Fix: sudo apt-get install -y docker.io" ;;
            *) echo "Missing: Docker. Install with your package manager: https://docs.docker.com/engine/install/"; manual=true ;;
        esac
    fi
fi

if [ -z "$actions" ]; then
    [ "$manual" = false ]
    exit
fi
if [ "$mode" = doctor ]; then exit 1; fi
if [ "$yes" = false ]; then
    printf 'Run the fixes shown above? [y/N] '
    read -r answer || answer=
    case "$answer" in
        y | Y | yes | YES) ;;
        *) echo "No changes made."; exit 1 ;;
    esac
fi

for action in $actions; do
    case "$action" in
        rustup)
            (
                installer=$(mktemp)
                trap 'rm -f "$installer"' EXIT
                curl -fsSL "$bootstrap" -o "$installer"
                sh "$installer" -y --profile minimal --default-toolchain none
            )
            PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
            export PATH ;;
        rust) rustup toolchain install "$rust" --profile default ;;
        override) rustup override set --path "$host" "$rust" ;;
        hermit_std) sh "$launcher" --install-std "$rust" ;;
        qemu)
            if [ "$manager" = brew ]; then brew install qemu
            else sudo apt-get install -y qemu-system-x86; fi ;;
        docker)
            if [ "$manager" = brew ]; then brew install --cask docker
            else sudo apt-get install -y docker.io; fi ;;
    esac
done
[ "$manual" = false ]
