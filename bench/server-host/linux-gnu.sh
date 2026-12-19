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

elapsed() {
    printf '%s: %s ms\n' "$1" "$(( ($(date +%s%N) - $2) / 1000000 ))"
}

for variant in http postgres; do
    app="$work/$variant"
    host="$work/host-$variant"
    set -- server
    if [ "$variant" = postgres ]; then set -- "$@" --db postgres; fi
    sh tools/new/new.sh "$@" "probe-$variant" "$app"
    start=$(date +%s%N)
    (cd "$app" && "$compiler" check --schema src/Main.punk)
    (cd "$app/.punk/host" && cargo build --release --locked)
    elapsed "$variant Cargo application build" "$start"
    python3 bench/server-host/prepare.py "$variant" "$app" "$host"
    start=$(date +%s%N)
    (cd "$host" && cargo build --release --locked --lib)
    elapsed "$variant reusable host build" "$start"
    start=$(date +%s%N)
    (cd "$app" && "$compiler" check --schema src/Main.punk)
    python3 bench/server-host/prepare.py --app-data-only "$variant" "$app" "$host"
    (cd "$app" && "$compiler" build --target=x64glibc --output="$host/libapp.a" src/Main.punk)

    cc -c "$host/app-data.c" -o "$host/app-data.o"
    archive="$CARGO_TARGET_DIR/release/libprobe_$variant.a"
    baseline="$CARGO_TARGET_DIR/release/probe-$variant"
    binary="$work/prebuilt-$variant"
    cc -Wl,--gc-sections -o "$binary" "$host/app-data.o" -Wl,--start-group \
        "$archive" "$host/libapp.a" -Wl,--end-group -ldl -lpthread -lm
    elapsed "$variant application build with reusable host" "$start"
    if cc -Wl,--gc-sections -o "$binary.missing-data" -Wl,--start-group \
        "$archive" "$host/libapp.a" -Wl,--end-group -ldl -lpthread -lm \
        2>"$host/missing-data.log"; then
        echo "$variant linked without mandatory app data" >&2
        exit 1
    fi
    grep -E 'undefined reference to .*punk_app_capabilities' "$host/missing-data.log"
    if [ "$variant" = postgres ]; then
        grep -E 'undefined reference to .*punk_app_schema' "$host/missing-data.log"
    fi
    for symbol in capabilities schema; do
        if [ "$symbol" = schema ] && [ "$variant" != postgres ]; then continue; fi
        sed "s/^const char punk_app_${symbol}\[\] = .*/const char punk_app_${symbol}[] = {0};/" \
            "$host/app-data.c" >"$host/empty-$symbol.c"
        cc -c "$host/empty-$symbol.c" -o "$host/empty-$symbol.o"
        cc -Wl,--gc-sections -o "$binary.empty-$symbol" "$host/empty-$symbol.o" -Wl,--start-group \
            "$archive" "$host/libapp.a" -Wl,--end-group -ldl -lpthread -lm
        if timeout 5 "$binary.empty-$symbol" 2>"$host/empty-$symbol.log"; then
            echo "$variant started with empty $symbol data" >&2
            exit 1
        fi
        case "$symbol" in
            capabilities) filename=capabilities.json ;;
            schema) filename=schema.sql ;;
        esac
        grep -Fx "missing linked app data: $filename" "$host/empty-$symbol.log"
    done
    strip -o "$work/cargo-$variant.stripped" "$baseline"
    strip -o "$binary.stripped" "$binary"
    wc -c "$archive" "$host/app-data.o" "$work/cargo-$variant.stripped" "$binary.stripped"
done
