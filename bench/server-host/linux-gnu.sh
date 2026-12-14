#!/bin/sh
# Run from the repository root with the pinned compiler and Rust installed.
set -eu

if [ "$(uname -s):$(uname -m)" != Linux:x86_64 ]; then
    echo "This probe supports Linux x86-64 GNU." >&2
    exit 1
fi

work=${1:?usage: sh bench/server-host/linux-gnu.sh NEW_OUTPUT_DIRECTORY}
mkdir "$work"
work=$(cd "$work" && pwd -P)
root=$(pwd -P)
compiler=${PUNK:-"$root/zig-out/bin/punk"}
case "$compiler" in
    /*) ;;
    *) echo "Set PUNK to the absolute path of the Punk compiler." >&2; exit 1 ;;
esac
export PUNK="$compiler"
CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-"$work/target"}
mkdir -p "$CARGO_TARGET_DIR"
CARGO_TARGET_DIR=$(cd "$CARGO_TARGET_DIR" && pwd -P)
export CARGO_TARGET_DIR

for variant in http postgres; do
    app="$work/$variant"
    host="$work/host-$variant"
    set -- server
    if [ "$variant" = postgres ]; then set -- "$@" --db postgres; fi
    sh tools/new/new.sh "$@" "probe-$variant" "$app"
    (cd "$app" && "$compiler" check --schema src/Main.punk)
    (cd "$app/.punk/host" && cargo build --release --locked)
    python3 bench/server-host/prepare.py "$variant" "$app" "$host"
    (cd "$host" && cargo build --release --locked --lib)
    (cd "$app" && "$compiler" build --target=x64glibc --output="$host/libapp.a" src/Main.punk)

    cc -c "$host/app-data.c" -o "$host/app-data.o"
    archive="$CARGO_TARGET_DIR/release/libprobe_$variant.a"
    baseline="$CARGO_TARGET_DIR/release/probe-$variant"
    binary="$work/prebuilt-$variant"
    cc -Wl,--gc-sections -o "$binary" "$host/app-data.o" -Wl,--start-group \
        "$archive" "$host/libapp.a" -Wl,--end-group -ldl -lpthread -lm
    strip -o "$work/cargo-$variant.stripped" "$baseline"
    strip -o "$binary.stripped" "$binary"
    wc -c "$archive" "$host/app-data.o" "$work/cargo-$variant.stripped" "$binary.stripped"
done
