#!/bin/sh
# A stack overflow in a request ends only that request on Hermit (ADR 0011,
# "Amendment: Hermit x86-64"; #214).
#
# 1. Generates a server with `punk new server`, gives it test/hermit-stack/Main.punk
#    (`GET /recurse/N` recurses N levels without a tail call), and boots it as a
#    Hermit unikernel with its unikernel.sh (4 workers). More deep requests than
#    workers, one at a time and 20 at once, each answer 500; shallow requests
#    keep answering 200 before, between and after them.
# 2. Boots test/hermit-stack-probe twice: a fault on an unmapped page and an
#    overflow of a task's own stack, both outside any request, with the stack
#    hook installed. Each must take the kernel's normal abort path once: no
#    recovery, no fault loop, no reset.
#
# Run from the repo root after `zig build`; needs QEMU and rustup. Set
# HERMIT_LOADER to a hermit-loader built before to skip building it.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
export PUNK="$punk"
port=${PORT:-8093}
base=http://localhost:$port
work=$(mktemp -d)
log="$work/app.log"
pid=""

cleanup() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
    pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

fail() {
    echo "hermit-stack: FAIL: $*" >&2
    echo "--- VM log (last 40 lines)" >&2
    tail -40 "$log" >&2 || true
    exit 1
}

# --- 1. The server ---------------------------------------------------------
(cd "$work" && "$punk" new server stack-app > /dev/null)
app="$work/stack-app"
cp test/hermit-stack/Main.punk "$app/src/Main.punk"
sed -i.bak 's/^log = true/log = false/' "$app/punk.toml" && rm -f "$app/punk.toml.bak"

# HERMIT_LOADER: a hermit-loader built before (it is otherwise built from the pinned source).
if [ -n "${HERMIT_LOADER:-}" ]; then
    mkdir -p "$app/.punk/host/target"
    cp "$HERMIT_LOADER" "$app/.punk/host/target/"
fi
# The generated unikernel.sh builds and boots from its own target/ (it does not
# follow CARGO_TARGET_DIR), so the app gets a fresh target dir of its own.
(unset CARGO_TARGET_DIR; PORT=$port exec sh "$app/.punk/host/unikernel.sh") > "$log" 2>&1 &
pid=$!
i=0
until curl -fsS -m 2 "$base/hello" > /dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 600 ] || fail "the server did not answer within 10 minutes"
    kill -0 "$pid" 2>/dev/null || fail "unikernel.sh stopped"
    sleep 1
done
echo "ok   [boot] the unikernel answers"

status() {
    curl -s -o /dev/null -m 20 -w '%{http_code}' "$base/$1" || true
}

[ "$(status recurse/1000)" = 200 ] || fail "a shallow recursion did not answer 200"
# Twice the number of workers, so a worker that died would show.
n=0
while [ "$n" -lt 8 ]; do
    got=$(status recurse/1000000)
    [ "$got" = 500 ] || fail "deep request $n answered '$got', not 500"
    [ "$(status hello)" = 200 ] || fail "/hello after deep request $n did not answer 200"
    n=$((n + 1))
done
echo "ok   [overflow] 8 deep requests answer 500, /hello keeps answering"

n=0
while [ "$n" -lt 20 ]; do
    status recurse/1000000 > "$work/burst-$n" &
    n=$((n + 1))
done
wait_burst=0
for f in "$work"/burst-*; do
    while [ ! -s "$f" ] && [ "$wait_burst" -lt 60 ]; do sleep 1; wait_burst=$((wait_burst + 1)); done
    [ "$(cat "$f")" = 500 ] || fail "a deep request in the burst answered '$(cat "$f")'"
done
[ "$(status recurse/1000)" = 200 ] || fail "a shallow recursion after the burst did not answer 200"
echo "ok   [burst] 20 deep requests at once answer 500, the server still answers"

overflows=$(grep -c "the request overflowed its stack" "$log" || true)
[ "$overflows" -ge 28 ] || fail "expected 28 'overflowed its stack' log lines, found $overflows"
if grep -q "Page fault (#PF)" "$log"; then fail "a request overflow reached the kernel's abort path"; fi
echo "ok   [log] every overflow was logged as a request error, none reached the kernel"

kill "$pid" 2>/dev/null || true
pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=""

# --- 2. Faults outside a request stay fatal ---------------------------------
app_target="$app/.punk/host/target"
loader=$(find "$app_target" -maxdepth 1 -name 'hermit-loader-x86_64-*' | head -1)
[ -n "$loader" ] || fail "no hermit-loader next to the app"
rust=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$app/.punk/host/rust-toolchain.toml")
probe_target="$work/probe-target"
rustup run "$rust" cargo build --quiet --release --target x86_64-unknown-hermit \
    --manifest-path test/hermit-stack-probe/Cargo.toml --target-dir "$probe_target"
probe="$probe_target/x86_64-unknown-hermit/release/stack_probe"
accel=""
[ -w /dev/kvm ] && accel="-enable-kvm"
for mode in unmapped overflow; do
    log="$work/probe-$mode.log"
    # The task stops and the machine idles, so the timeout ends the VM.
    # shellcheck disable=SC2086
    timeout 30 qemu-system-x86_64 $accel \
        -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
        -smp 1 -m 256M -display none -serial stdio \
        -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
        -kernel "$loader" -initrd "$probe" -append "env=PROBE=$mode" > "$log" 2>&1 || true
    grep -q "stack-probe: hook installed, mode=$mode" "$log" || fail "probe $mode did not start"
    if grep -q "stack-probe: survived" "$log"; then fail "probe $mode recovered from a fault outside a request"; fi
    [ "$(grep -c "page_fault_linear_address" "$log")" = 1 ] || fail "probe $mode: expected exactly one page fault"
    [ "$(grep -c "Welcome to Hermit" "$log")" = 1 ] || fail "probe $mode: the machine reset"
    echo "ok   [fatal] probe $mode: one page fault, the kernel stopped the task"
done

echo "hermit-stack: all checks passed"
