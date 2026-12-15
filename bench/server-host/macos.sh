#!/bin/sh
# Run from the checkout root with Zig, Xcode command-line tools and pinned Rust.
set -eu

if [ "$(uname -s):$(uname -m)" != Darwin:arm64 ]; then
    echo "This probe requires Apple Silicon macOS." >&2
    exit 1
fi

work=${1:?usage: sh bench/server-host/macos.sh NEW_OUTPUT_DIRECTORY}
mkdir "$work"
work=$(cd "$work" && pwd -P)
export PUNK=${PUNK:-"$PWD/zig-out/bin/punk"}
target=${CARGO_TARGET_DIR:-"$work/target"}
mkdir -p "$target"
CARGO_TARGET_DIR=$(cd "$target" && pwd -P)
export CARGO_TARGET_DIR

elapsed() {
    python3 -c 'import sys,time; print(f"{sys.argv[1]}: {(time.monotonic_ns() - int(sys.argv[2])) / 1e9:.3f} s")' "$@"
}

for variant in http postgres; do
    app="$work/$variant"
    host="$work/host-$variant"
    set -- server
    if [ "$variant" = postgres ]; then set -- "$@" --db postgres; fi
    sh tools/new/new.sh "$@" "probe-$variant" "$app"
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    (cd "$app" && "$PUNK" check --schema src/Main.punk)
    (cd "$app/.punk/host" && cargo build --release --locked)
    elapsed "$variant Cargo application build" "$start"
    python3 bench/server-host/prepare.py "$variant" "$app" "$host"
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    if ! (cd "$host" && cargo rustc --release --locked --lib -- --print native-static-libs) >"$host/rustc.log" 2>&1; then
        cat "$host/rustc.log" >&2
        exit 1
    fi
    elapsed "$variant reusable host build" "$start"
    # rustc prints linker arguments as whitespace-separated flags.
    libs=$(sed -n 's/^note: native-static-libs: //p' "$host/rustc.log")
    if [ -z "$libs" ]; then
        cat "$host/rustc.log" >&2
        exit 1
    fi
    set -f
    set -- $libs
    set +f
    start=$(python3 -c "import time; print(time.monotonic_ns())")
    (cd "$app" && "$PUNK" check --schema src/Main.punk)
    python3 bench/server-host/prepare.py --app-data-only "$variant" "$app" "$host"
    (cd "$app" && "$PUNK" build --target=arm64mac --output="$host/libapp.a" src/Main.punk)
    cc -c "$host/app-data.c" -o "$host/app-data.o"
    binary="$work/prebuilt-$variant"
    cc -Wl,-dead_strip -o "$binary" "$host/app-data.o" \
        "$CARGO_TARGET_DIR/release/libprobe_$variant.a" "$host/libapp.a" "$@"
    elapsed "$variant application build with reusable host" "$start"
    strip -x -o "$work/cargo-$variant.stripped" "$CARGO_TARGET_DIR/release/probe-$variant"
    strip -x -o "$binary.stripped" "$binary"
    wc -c "$work/cargo-$variant.stripped" "$binary.stripped"
done

port=${PORT:-48133}
HOST=127.0.0.1 PORT="$port" "$work/prebuilt-http.stripped" >"$work/http.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
body=$(curl --retry 5 --retry-connrefused -fsS "http://127.0.0.1:$port/hello") ||
    { cat "$work/http.log" >&2; exit 1; }
test "$body" = '{"hello":"world"}'
echo "Apple Silicon HTTP smoke passed."
