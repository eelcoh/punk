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
#
# HERMIT_STACK_VMM=firecracker runs the same checks under Firecracker with
# Hermit's Linux-boot loader (ADR 0020, #267) instead of QEMU: set FIRECRACKER
# to the Firecracker binary and FIRECRACKER_LOADER to hermit-loader-x86_64-linux
# (v0.5.8). It needs KVM, sudo and dnsmasq; the app is built for virtio-MMIO
# and reached on a tap device (172.31.42.2) instead of QEMU's port forward.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
export PUNK="$punk"
vmm=${HERMIT_STACK_VMM:-qemu}
port=${PORT:-8093}
base=http://localhost:$port
work=$(mktemp -d)
log="$work/app.log"
pid=""
guest_ip=172.31.42.2
guest_mac=02:00:00:00:42:02
if [ "$vmm" = firecracker ]; then
    : "${FIRECRACKER:?set FIRECRACKER to the Firecracker binary}"
    : "${FIRECRACKER_LOADER:?set FIRECRACKER_LOADER to hermit-loader-x86_64-linux}"
    base=http://$guest_ip:$port
fi

cleanup() {
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
    pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
    if [ "$vmm" = firecracker ]; then
        if [ -f "$work/dnsmasq.pid" ]; then sudo kill "$(cat "$work/dnsmasq.pid")" 2>/dev/null || true; fi
        sudo ip link delete punkstk0 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

fail() {
    echo "hermit-stack: FAIL: $*" >&2
    echo "--- VM log (last 40 lines)" >&2
    tail -40 "$log" >&2 || true
    exit 1
}

kvm_access() {
    # The runner can reset the KVM device ACL between fresh VMMs.
    [ -r /dev/kvm ] && [ -w /dev/kvm ] || sudo setfacl -m "u:$(id -un):rw" /dev/kvm
}

# Boots a Hermit image under Firecracker: firecracker_boot IMAGE BOOT_ARGS NET (yes|no).
# The console goes to stdout; Firecracker's own log to $work/firecracker.log.
firecracker_boot() {
    net=""
    if [ "$3" = yes ]; then
        net=', "network-interfaces": [{"iface_id": "eth0", "host_dev_name": "punkstk0", "guest_mac": "'$guest_mac'"}]'
    fi
    printf '{"boot-source": {"kernel_image_path": "%s", "initrd_path": "%s", "boot_args": "%s"}, "drives": [], "machine-config": {"vcpu_count": 1, "mem_size_mib": 256, "smt": false}%s}\n' \
        "$FIRECRACKER_LOADER" "$1" "$2" "$net" > "$work/firecracker.json"
    : > "$work/firecracker.log"
    kvm_access
    exec "$FIRECRACKER" --no-api --config-file "$work/firecracker.json" \
        --log-path "$work/firecracker.log" --level Info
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
if [ "$vmm" = firecracker ]; then
    # Firecracker has virtio-MMIO, not PCI: the app's kernel drops acpi and pci.
    host="$app/.punk/host"
    sed -i.bak 's/"acpi", "pci", "tcp"/"tcp"/' "$host/Cargo.toml" && rm -f "$host/Cargo.toml.bak"
    grep -q '^hermit = .*features = \["tcp", "dhcpv4", "dns", "virtio-net"\]' "$host/Cargo.toml" \
        || fail "could not select the MMIO kernel features"
    rust=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$host/rust-toolchain.toml")
    (cd "$host" && unset CARGO_TARGET_DIR && rustup run "$rust" cargo build --quiet --locked \
        --release --target x86_64-unknown-hermit)
    sudo ip tuntap add dev punkstk0 mode tap user "$(id -un)"
    sudo ip addr add 172.31.42.1/24 dev punkstk0
    sudo ip link set punkstk0 up
    sudo dnsmasq --conf-file=/dev/null --interface=punkstk0 --bind-interfaces --port=0 \
        --dhcp-range=$guest_ip,static,255.255.255.0,1h --dhcp-host="$guest_mac,$guest_ip" \
        --dhcp-leasefile="$work/dhcp.leases" --pid-file="$work/dnsmasq.pid"
    (firecracker_boot "$host/target/x86_64-unknown-hermit/release/stack-app" "env=PORT=$port" yes) > "$log" 2>&1 &
    pid=$!
else
    (unset CARGO_TARGET_DIR; PORT=$port exec sh "$app/.punk/host/unikernel.sh") > "$log" 2>&1 &
    pid=$!
fi
i=0
until curl -fsS -m 2 "$base/hello" > /dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 600 ] || fail "the server did not answer within 10 minutes"
    kill -0 "$pid" 2>/dev/null || fail "the VM stopped"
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

# HERMIT_STACK_BURSTS: how many bursts of 20 (1 in CI; more to chase #281 locally).
bursts=${HERMIT_STACK_BURSTS:-1}
round=0
while [ "$round" -lt "$bursts" ]; do
    rm -f "$work"/burst-* "$work"/timing-*
    n=0
    while [ "$n" -lt 20 ]; do
        (curl -s -o /dev/null -m 20 -w '%{http_code}' "$base/recurse/1000000" > "$work/burst-$n" 2> /dev/null || true
         date -u +"burst $n done %H:%M:%S.%N" > "$work/timing-$n") &
        n=$((n + 1))
    done
    wait_burst=0
    for f in "$work"/burst-*; do
        while [ ! -s "$f" ] && [ "$wait_burst" -lt 60 ]; do sleep 1; wait_burst=$((wait_burst + 1)); done
        [ "$(cat "$f")" = 500 ] || fail "a deep request in the burst answered '$(cat "$f")'"
    done
    [ "$(status recurse/1000)" = 200 ] || fail "a shallow recursion after the burst did not answer 200"
    round=$((round + 1))
done
echo "ok   [burst] $bursts x 20 deep requests at once answer 500, the server still answers"

# Every request that answered 500 wrote its log line before the answer went out, so all
# lines should be there now. Wait a little anyway, and count again after the VM stops, so a
# shortfall says whether lines came late or never (#281).
expected=$((8 + 20 * bursts))
count_overflows() { grep -c "the request overflowed its stack" "$1" || true; }
overflows=$(count_overflows "$log")
at_once=$overflows
counted_at=$(date -u +%H:%M:%S.%N)
waited=0
while [ "$overflows" -lt "$expected" ] && [ "$waited" -lt 10 ]; do
    sleep 1
    waited=$((waited + 1))
    overflows=$(count_overflows "$log")
done
if [ "$at_once" != "$expected" ]; then
    # Diagnosis for #281: the lines that came late, last in the file, with the guest's
    # timestamps, next to the ones before them and the host's clock when the count started.
    echo "--- late overflow lines: $at_once of $expected at $counted_at (host UTC); the last ones:"
    tail -n 30 "$log"
    echo "--- curl timings of the last burst (time_starttransfer, time_total, local time at end):"
    cat "$work"/timing-* 2>/dev/null || true
fi
if [ "$overflows" != "$expected" ]; then
    first=$overflows
    kill "$pid" 2>/dev/null || true
    pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=""
    after=$(count_overflows "$log")
    # Two lines run together would count once with grep -c.
    occurrences=$(grep -o "the request overflowed its stack" "$log" | wc -l | tr -d ' ')
    echo "--- every line with 'overflowed' (#281)" >&2
    grep -n "overflowed" "$log" >&2 || true
    fail "expected $expected 'overflowed its stack' log lines, found $first after ${waited}s, $after after the VM stopped ($occurrences occurrences)"
fi
if grep -q "Page fault (#PF)" "$log"; then fail "a request overflow reached the kernel's abort path"; fi
echo "ok   [log] every overflow was logged as a request error, none reached the kernel ($at_once of $expected lines at once, all after ${waited}s)"

kill "$pid" 2>/dev/null || true
pkill -f "hostfwd=tcp::$port-" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
pid=""

# --- 2. Faults outside a request stay fatal ---------------------------------
if [ "$vmm" = firecracker ]; then
    loader=$FIRECRACKER_LOADER
else
    loader=$(find "$app/.punk/host/target" -maxdepth 1 -name 'hermit-loader-x86_64-*' | head -1)
    [ -n "$loader" ] || fail "no hermit-loader next to the app"
fi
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
    if [ "$vmm" = firecracker ]; then
        (firecracker_boot "$probe" "env=PROBE=$mode" no) > "$log" 2>&1 &
        probe_pid=$!
        sleep 30
        kill "$probe_pid" 2>/dev/null || true
        wait "$probe_pid" 2>/dev/null || true
    else
        # shellcheck disable=SC2086
        timeout 30 qemu-system-x86_64 $accel \
            -cpu qemu64,apic,fsgsbase,fxsr,rdrand,rdseed,rdtscp,xsave,xsaveopt \
            -smp 1 -m 256M -display none -serial stdio \
            -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
            -kernel "$loader" -initrd "$probe" -append "env=PROBE=$mode" > "$log" 2>&1 || true
    fi
    grep -q "stack-probe: hook installed, mode=$mode" "$log" || fail "probe $mode did not start"
    if grep -q "stack-probe: survived" "$log"; then fail "probe $mode recovered from a fault outside a request"; fi
    [ "$(grep -c "page_fault_linear_address" "$log")" = 1 ] || fail "probe $mode: expected exactly one page fault"
    [ "$(grep -c "Welcome to Hermit" "$log")" = 1 ] || fail "probe $mode: the machine reset"
    echo "ok   [fatal] probe $mode: one page fault, the kernel stopped the task"
done

echo "hermit-stack: all checks passed ($vmm)"
