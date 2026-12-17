#!/usr/bin/env bash
# SPIKE (#233, ADR 0020): containerd runs a Hermit guest under Firecracker through the
# existing runc-v2 shim, with `--runc-binary` (the shim's BinaryName) pointing at
# test/firecracker-oci (punk-microvm).
#
#   test/firecracker-oci.sh FIRECRACKER LOADER APP PROBE OUT_DIR
#
# APP: a Hermit HTTP server answering GET /hello (test/hermit-stack/Main.punk) built for
# Firecracker (virtio-MMIO). PROBE: test/hermit-boot-probe. Needs KVM, sudo, docker (to
# build the scratch images), containerd's ctr and dnsmasq. Checks:
#   - the app answers 200 through the tap; its console reaches ctr's stdout (the shim's log);
#   - `ctr task kill` (SIGTERM) stops it: ctr exits 143, the task, container, runtime state
#     and Firecracker are gone;
#   - the probe's own exit status reaches ctr: 0, 3 (exit(3)) and 255 (a Rust panic);
# and writes the runtime calls the shim made to OUT_DIR/calls.log.
set -euo pipefail

firecracker=$(realpath "$1") loader=$(realpath "$2") app=$(realpath "$3") probe=$(realpath "$4")
out=$(mkdir -p "$5" && realpath "$5")
ns=punk
runtime_dir="$RUNNER_TEMP/punk-microvm"
state_root=/run/containerd/runc/$ns
guest_ip=172.31.42.2
mac=02:00:00:00:42:02

fail() {
    echo "::error::firecracker-oci: $*"
    exit 1
}

# --- The runtime: punk-microvm, with Firecracker and the host settings next to it -------
cargo build --quiet --locked --release --manifest-path test/firecracker-oci/Cargo.toml \
    --target-dir "$RUNNER_TEMP/punk-microvm-target"
mkdir -p "$runtime_dir"
cp "$RUNNER_TEMP/punk-microvm-target/release/punk-microvm" "$firecracker" "$runtime_dir/"
mv "$runtime_dir/$(basename "$firecracker")" "$runtime_dir/firecracker" 2>/dev/null || true
printf '{"tap": "punkfc0", "mac": "%s"}\n' "$mac" > "$runtime_dir/punk-microvm.json"

# --- The images: scratch, with the loader and the guest ----------------------------------
image() {
    local name=$1 guest=$2 dir
    dir=$(mktemp -d)
    cp "$loader" "$dir/hermit-loader"
    cp "$guest" "$dir/app"
    printf 'FROM scratch\nCOPY hermit-loader /hermit-loader\nCOPY app /app\nENTRYPOINT ["/app"]\n' > "$dir/Dockerfile"
    docker build --quiet --tag "punk-microvm-$name:spike" "$dir" > /dev/null
    docker save "punk-microvm-$name:spike" | sudo ctr -n "$ns" image import - > /dev/null
}
image app "$app"
image probe "$probe"

# --- The network: a tap with DHCP, the guest's MAC reserved ------------------------------
cleanup() {
    if [ -f "$RUNNER_TEMP/punk-oci-dnsmasq.pid" ]; then
        sudo kill "$(cat "$RUNNER_TEMP/punk-oci-dnsmasq.pid")" || true
    fi
    sudo ip link delete punkfc0 2>/dev/null || true
    sudo cat "$state_root/punk-microvm-calls.log" > "$out/calls.log" 2>/dev/null || true
}
trap cleanup EXIT
sudo ip tuntap add dev punkfc0 mode tap
sudo ip addr add 172.31.42.1/24 dev punkfc0
sudo ip link set punkfc0 up
sudo dnsmasq --conf-file=/dev/null --interface=punkfc0 --bind-interfaces --port=0 \
    --dhcp-range=172.31.42.2,static,255.255.255.0,1h --dhcp-host="$mac,$guest_ip" \
    --dhcp-leasefile="$RUNNER_TEMP/punk-oci-dhcp.leases" \
    --pid-file="$RUNNER_TEMP/punk-oci-dnsmasq.pid"

kvm_access() {
    # The runner can reset the KVM device ACL between fresh VMMs.
    [ -r /dev/kvm ] && [ -w /dev/kvm ] || sudo setfacl -m "u:$(id -un):rw" /dev/kvm
}

run() {
    local id=$1 image=$2
    shift 2
    kvm_access
    sudo ctr -n "$ns" run --rm --runc-binary "$runtime_dir/punk-microvm" "$@" \
        "docker.io/library/punk-microvm-$image:spike" "$id"
}

gone() {
    local id=$1
    if sudo ctr -n "$ns" task ls -q | grep -qx "$id"; then fail "$id: the task is still there"; fi
    if sudo ctr -n "$ns" containers ls -q | grep -qx "$id"; then fail "$id: the container is still there"; fi
    if sudo test -e "$state_root/$id"; then fail "$id: runtime state left in $state_root/$id"; fi
    if pgrep -f "$runtime_dir/firecracker" > /dev/null; then fail "$id: a Firecracker process is left"; fi
}

# --- 1. The server: HTTP 200, console in the shim's log, orderly kill -------------------
console="$out/app.console"
run oci-app app --env PORT=8080 > "$console" 2>&1 &
ctr_pid=$!
up=no
for _ in $(seq 120); do
    if curl -fsS -m 1 --noproxy '*' "http://$guest_ip:8080/hello" > "$out/hello.json" 2>/dev/null; then
        up=yes
        break
    fi
    kill -0 "$ctr_pid" 2>/dev/null || break
    sleep 0.5
done
[ "$up" = yes ] || { cat "$console"; fail "the app did not answer GET /hello with 200"; }
echo "ok   [http] GET /hello through the shim and Firecracker: $(cat "$out/hello.json")"
sudo ctr -n "$ns" task ls | tee "$out/task-running.txt"
grep -q '^oci-app .*RUNNING' "$out/task-running.txt" || fail "the task is not RUNNING"
sudo ctr -n "$ns" task kill oci-app
status=0
wait "$ctr_pid" || status=$?
[ "$status" = 143 ] || { cat "$console"; fail "ctr exited $status after SIGTERM, expected 143"; }
echo "ok   [kill] SIGTERM stopped the task: ctr exited 143"
grep -q 'punk-microvm: Firecracker started' "$console" || fail "no runtime line in the task's stdio"
grep -q 'oci-app listens on' "$console" || fail "the guest console did not reach the task's stdio"
echo "ok   [logs] the guest console reached the shim's stdio"
gone oci-app
echo "ok   [delete] task, container, runtime state and Firecracker are gone"

# --- 2. The guest's exit status reaches containerd --------------------------------------
probe_case() {
    local id=$1 want=$2
    shift 2
    status=0
    run "$id" probe "$@" > "$out/$id.console" 2>&1 || status=$?
    [ "$status" = "$want" ] || { cat "$out/$id.console"; fail "$id: ctr exited $status, expected $want"; }
    gone "$id"
    echo "ok   [exit] $id: ctr exited $status"
}
probe_case probe-exit-0 0
probe_case probe-exit-3 3 --env PROBE=exit-3
probe_case probe-panic 255 --env PROBE=panic

cleanup
trap - EXIT
echo "--- runtime calls made by the shim (global flags removed)"
sed 's/^--root [^ ]* --log [^ ]* --log-format [^ ]* //' "$out/calls.log" | tee "$out/calls-short.log"
echo "firecracker-oci: all checks passed"
