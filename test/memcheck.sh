#!/bin/sh
# Runs compiled punk apps under valgrind (#354; docs/security.md T6): the test binaries of the
# TUI and server test hosts below, built for the dynamically linked glibc target. Fails on any
# invalid read, write or free, or use of uninitialised memory. Leaks at exit are reported but
# don't fail it.
#
# Two checks that it sees what the apps allocate:
# - every binary must show a non-zero allocation count (a static musl build shows none);
# - a canary test that frees a Roc allocation twice must fail under valgrind.
#
# Needs valgrind, and the compiler: `zig build` first, or PUNK=<punk>.
# MEMCHECK_KEEP=1 keeps the valgrind logs (their directory is printed).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export PUNK="${PUNK:-$root/zig-out/bin/punk}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/target/ci}"
command -v valgrind > /dev/null || { echo "memcheck.sh: valgrind is not installed" >&2; exit 2; }

# The crates whose test binaries run under valgrind.
crates="
test/ui/inputs/.punk/host
test/ui/nested-edit/.punk/host
examples/catalog/.punk/host
examples/shortener/.punk/host
test/server-abi
"

logs=$(mktemp -d)
if [ "${MEMCHECK_KEEP:-}" = 1 ]; then
    echo "memcheck.sh: valgrind logs in $logs"
else
    trap 'rm -rf "$logs"' EXIT
fi

target=$(rustc -vV | sed -n 's/^host: //p')
case "$target" in
    *-linux-gnu) ;;
    *) echo "memcheck.sh: needs a *-linux-gnu host (valgrind sees no allocations in static musl builds), not $target" >&2; exit 2 ;;
esac

memcheck() { # log binary args...
    log=$1
    shift
    valgrind --tool=memcheck --error-exitcode=99 --track-origins=yes --num-callers=40 \
        --leak-check=summary --errors-for-leak-kinds=none \
        --suppressions="$root/test/memcheck/valgrind.supp" \
        --log-file="$log" "$@"
}

allocations() { # log -> the number of allocations valgrind counted
    sed -n 's/.*total heap usage: \([0-9,]*\) allocs.*/\1/p' "$1" | tr -d , | head -n 1
}

failed=0
n=0
for crate in $crates; do
    echo "== $crate"
    bins=$(cd "$crate" && cargo test --locked --no-run --message-format=json 2> "$logs/build.err" |
        python3 -c 'import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if m.get("reason") == "compiler-artifact" and m.get("executable") and m.get("profile", {}).get("test"):
        print(m["executable"])') || { cat "$logs/build.err" >&2; exit 1; }
    [ -n "$bins" ] || { echo "memcheck.sh: no test binaries in $crate" >&2; exit 1; }
    for bin in $bins; do
        n=$((n + 1))
        log="$logs/$n-$(basename "$bin").log"
        status=0
        (cd "$crate" && memcheck "$log" "$bin" --test-threads=1 -q) > "$logs/out" 2>&1 || status=$?
        allocs=$(allocations "$log")
        if [ "$status" != 0 ]; then
            echo "FAIL $(basename "$bin") (exit $status)"
            cat "$logs/out"
            cat "$log"
            failed=1
        elif [ -z "$allocs" ] || [ "$allocs" = 0 ]; then
            echo "FAIL $(basename "$bin"): valgrind counted no allocations"
            cat "$log"
            failed=1
        else
            echo "ok   $(basename "$bin") ($allocs allocations)"
        fi
    done
done

# The canary: a double free of a Roc allocation must fail.
echo "== canary"
canary=$(cd test/ui/nested-edit/.punk/host &&
    cargo test --locked --no-run --message-format=json --test memcheck_canary 2> /dev/null |
    python3 -c 'import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if m.get("reason") == "compiler-artifact" and m.get("target", {}).get("name") == "memcheck_canary":
        print(m["executable"])')
[ -n "$canary" ] || { echo "memcheck.sh: the canary test did not build" >&2; exit 1; }
status=0
memcheck "$logs/canary.log" "$canary" --ignored --exact memcheck_canary_double_free > /dev/null 2>&1 || status=$?
if [ "$status" = 99 ] && grep -q 'Invalid free' "$logs/canary.log"; then
    echo "ok   the double free fails under valgrind"
else
    echo "FAIL the canary's double free was not reported (exit $status)"
    cat "$logs/canary.log"
    failed=1
fi

exit $failed
