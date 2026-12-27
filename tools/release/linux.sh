#!/bin/sh
# Build every Linux release executable against Debian 12's glibc 2.36, then
# install and exercise the archive in a clean Debian 12 container. Run on the
# architecture being released (x86-64 or arm64), with the pinned Zig on PATH.
set -eu
version=${1:?usage: sh tools/release/linux.sh VERSION}
engine=${PUNK_CONTAINER_ENGINE:-docker}
root=$(pwd -P)
zig_dir=$(cd "$(dirname "$(command -v zig)")" && pwd -P)
git_dir=$(git rev-parse --path-format=absolute --git-common-dir)
name=${PUNK_RELEASE_CONTAINER_NAME:-punk-release-$$}

# No host Cargo artifacts or libraries enter the build. In particular, rustc
# invoked by build.zig and cargo invoked by package.sh use this same sysroot.
# shellcheck disable=SC2016 # Expanded by the container's shell.
"$engine" run --rm --name "$name-build" --security-opt label=disable \
    -v "$root:/work" -v "$zig_dir:/opt/zig:ro" -v "$git_dir:$git_dir:ro" \
    -w /work \
    docker.io/library/rust:1.97.1-slim-bookworm@sha256:2775a09d208ff0d7c1f50490c45b62db929e87ba1dcbc3f2132ac71a704bcdd3 \
    sh -eu -c '
        apt-get update -q
        apt-get install -y -q --no-install-recommends build-essential git curl xz-utils python3 pkg-config libssl-dev
        export PATH="/opt/zig:$PATH"
        export CARGO_TARGET_DIR=/work/target/release-linux
        export PUNK_MICROVM_TARGET_DIR=/work/target/release-linux-microvm
        export ZIG_GLOBAL_CACHE_DIR=/work/target/release-zig
        git config --global --add safe.directory /work
        test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36"
        case "$(uname -m)" in
            x86_64) target=x86_64-linux-gnu.2.36 ;;
            aarch64) target=aarch64-linux-gnu.2.36 ;;
            *) echo "unsupported Linux release architecture" >&2; exit 1 ;;
        esac
        zig build --cache-dir .zig-cache-release-linux -Doptimize=ReleaseSafe -Dcpu=baseline -Dtarget="$target"
        sh test/setup.sh
        sh test/golden.sh
        sh tools/release/package.sh "$1"
    ' sh "$version"

case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) exit 1 ;;
esac
"$engine" run --rm --name "$name-smoke" --security-opt label=disable \
    -v "$root:/work:ro" -w /work \
    docker.io/library/debian:bookworm@sha256:b67460dbc208490b4a9bc304fbf64bdbba683ac535343686e2fe5639eeffd9e6 \
    sh tools/release/try.sh --linux-smoke "dist/punk-$version-linux-$arch.tar.gz"
