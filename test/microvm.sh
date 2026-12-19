#!/usr/bin/env bash
# The microVM runtime in the app binary (ADR 0020, amendment "one runtime in the app binary"):
# containerd runs punk server images as Firecracker microVMs through its runc-v2 shim, with
# `--runc-binary` (the shim's BinaryName) pointing at the app's own Linux binary or at the
# node's `punk-microvm`, and per-task networking from CNI (`ctr run --cni`).
#
#   test/microvm.sh FIRECRACKER LOADER GUEST APP NODE PROBES OUT_DIR
#
# GUEST: test/microvm/Main.punk built for Hermit under Firecracker (virtio-MMIO, no DHCP).
# APP: the same app built for Linux: the runtime in the app binary (choice A, local ctr).
# NODE: platforms/server/microvm (`libexec/punk-microvm`, choice B).
# PROBES: a directory with test/hermit-boot-probe built per PROBE_MODE: boot_probe-exit-0,
# -exit-3, -panic and -wait. Needs KVM, sudo, docker (to build the scratch images),
# containerd's ctr and the CNI plugins in /opt/cni/bin. Checks:
#   - http: the guest answers 200 on the pod IP from CNI, with its setting delivered;
#   - secrets: the setting reaches the guest through MMDS only, MMDS is cleared after the
#     guest's "secrets loaded" line, and the value is in no file, log, command line or
#     environment of the runtime or Firecracker; other variables are dropped by name;
#   - shutdown: `ctr task kill` (SIGTERM) drains the guest, which exits 0, so ctr exits 0;
#     a guest that ignores it stops on a second SIGTERM (143);
#   - the guest's exit status reaches ctr: 0, 3 and 255 (a panic);
#   - refusals: an unknown contract version and host networking;
#   - delete: task, container, runtime state and Firecracker are gone after each run;
# and writes the runtime calls the shim made to OUT_DIR/calls.log.
set -euo pipefail

firecracker=$(realpath "$1") loader=$(realpath "$2") guest=$(realpath "$3")
app=$(realpath "$4") node=$(realpath "$5") probes=$(realpath "$6")
out=$(mkdir -p "$7" && realpath "$7")
ns=punk
state_root=/run/containerd/runc/$ns
marker="punk-marker-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"

fail() {
    echo "::error::microvm: $*"
    exit 1
}

# --- The runtimes, each with Firecracker next to it ---------------------------------------
runtime_app="$RUNNER_TEMP/rt-app"
runtime_node="$RUNNER_TEMP/rt-node"
mkdir -p "$runtime_app" "$runtime_node"
cp "$app" "$runtime_app/microvm-app"
cp "$node" "$runtime_node/punk-microvm"
cp "$firecracker" "$runtime_app/firecracker"
cp "$firecracker" "$runtime_node/firecracker"

# --- The images: scratch, with the loader, the guest and the contract file ---------------
image() {
    local name=$1 guest=$2 contract=$3 settings=$4 dir
    dir=$(mktemp -d)
    cp "$loader" "$dir/hermit-loader"
    cp "$guest" "$dir/app"
    printf '{"contract": %s, "guest": "/app", "loader": "/hermit-loader", "settings": %s}\n' \
        "$contract" "$settings" > "$dir/punk-microvm.json"
    printf 'FROM scratch\nCOPY hermit-loader /hermit-loader\nCOPY app /app\nCOPY punk-microvm.json /punk-microvm.json\nENTRYPOINT ["/app"]\n' > "$dir/Dockerfile"
    docker build --quiet --tag "punk-microvm-$name:test" "$dir" > /dev/null
    docker save "punk-microvm-$name:test" | sudo ctr -n "$ns" image import - > /dev/null
}
image app "$guest" 1 '["MARKER"]'
image future "$guest" 2 '["MARKER"]'
for mode in exit-0 exit-3 panic wait; do
    image "probe-$mode" "$probes/boot_probe-$mode" 1 '[]'
done

cleanup() {
    sudo cat "$state_root/punk-microvm-calls.log" > "$out/calls.log" 2>/dev/null || true
}
trap cleanup EXIT

kvm_access() {
    # The runner can reset the KVM device ACL between fresh VMMs.
    [ -r /dev/kvm ] && [ -w /dev/kvm ] || sudo setfacl -m "u:$(id -un):rw" /dev/kvm
}

# run RUNTIME ID IMAGE [ctr run flags...]
run() {
    local runtime=$1 id=$2 image=$3
    shift 3
    kvm_access
    sudo ctr -n "$ns" run --rm --runc-binary "$runtime" "$@" \
        "docker.io/library/punk-microvm-$image:test" "$id"
}

gone() {
    local id=$1
    if sudo ctr -n "$ns" task ls -q | grep -qx "$id"; then fail "$id: the task is still there"; fi
    if sudo ctr -n "$ns" containers ls -q | grep -qx "$id"; then fail "$id: the container is still there"; fi
    if sudo test -e "$state_root/$id"; then fail "$id: runtime state left in $state_root/$id"; fi
    if pgrep -x firecracker > /dev/null; then fail "$id: a Firecracker process is left"; fi
}

# guest_ip CONSOLE: the pod IP the runtime gave the guest, from its log line.
guest_ip() {
    sed -n 's/^punk-microvm: guest network \([0-9.]*\)\/.*/\1/p' "$1" | tail -1
}

# serve RUNTIME ID: starts the app, waits for GET /hello, leaves ctr in the background.
serve() {
    local runtime=$1 id=$2 console="$out/$2.console" ip
    run "$runtime" "$id" app --cni --env PORT=8080 --env "MARKER=$marker" \
        --env UNDECLARED=dropped > "$console" 2>&1 &
    ctr_pid=$!
    for _ in $(seq 120); do
        ip=$(guest_ip "$console")
        if [ -n "$ip" ] && curl -fsS -m 1 --noproxy '*' "http://$ip:8080/hello" > "$out/$id.hello" 2>/dev/null; then
            return 0
        fi
        kill -0 "$ctr_pid" 2>/dev/null || break
        sleep 0.5
    done
    cat "$console"
    fail "$id: the app did not answer GET /hello with 200"
}

# stop ID WANT: SIGTERM through ctr, then ctr must exit WANT.
stop() {
    local id=$1 want=$2 status=0
    sudo ctr -n "$ns" task kill "$id"
    # Fail with the console instead of hanging until the job times out.
    for _ in $(seq 60); do kill -0 "$ctr_pid" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$ctr_pid" 2>/dev/null && { cat "$out/$id.console"; fail "$id: still running 30 s after SIGTERM"; }
    wait "$ctr_pid" || status=$?
    [ "$status" = "$want" ] || { cat "$out/$id.console"; fail "$id: ctr exited $status after SIGTERM, expected $want"; }
}

# --- 1. The app as its own runtime: HTTP, settings through MMDS, graceful stop -----------
serve "$runtime_app/microvm-app" app-a
[ "$(cat "$out/app-a.hello")" = "${#marker}" ] ||
    fail "the guest's setting has length $(cat "$out/app-a.hello"), expected ${#marker}"
echo "ok   [http] GET /hello on the CNI pod IP through the app binary as runtime; the setting arrived"
for _ in $(seq 40); do
    grep -q 'settings cleared from MMDS' "$out/app-a.console" && break
    sleep 0.25
done
grep -q 'settings cleared from MMDS (guest loaded them)' "$out/app-a.console" ||
    { cat "$out/app-a.console"; fail "MMDS was not cleared after the guest loaded its settings"; }
echo "ok   [secrets] MMDS cleared after the guest's \"secrets loaded\" line"
grep -q 'dropped environment variable UNDECLARED' "$out/app-a.console" ||
    fail "an undeclared variable was not dropped by name"
fc=$(pgrep -x firecracker | head -1)
[ -n "$fc" ] || fail "no Firecracker process while the app runs"
leaks=$(
    {
        sudo grep -rl -- "$marker" "$state_root" 2>/dev/null || true
        sudo grep -l -- "$marker" "/proc/$fc/cmdline" "/proc/$fc/environ" 2>/dev/null || true
        for p in $(pgrep -f -- "__supervise"); do
            sudo grep -l -- "$marker" "/proc/$p/cmdline" 2>/dev/null || true
        done
        grep -l -- "$marker" "$out/app-a.console" || true
    } | sort -u
)
[ -z "$leaks" ] || fail "the setting's value leaked into: $leaks"
echo "ok   [secrets] the value is in no runtime file, log, command line or Firecracker environment"
stop app-a 0
grep -q 'punk-microvm: draining' "$out/app-a.console" || fail "the guest did not drain"
grep -q '"graceful":true' "$out/app-a.console" || fail "the runtime did not record a graceful stop"
echo "ok   [shutdown] SIGTERM drained the guest: it exited 0 and so did ctr"
gone app-a
echo "ok   [delete] task, container, runtime state and Firecracker are gone"

# --- 2. The node's runtime (punk-microvm) runs the same image ----------------------------
serve "$runtime_node/punk-microvm" app-b
echo "ok   [node] GET /hello through libexec/punk-microvm"
stop app-b 0
gone app-b
echo "ok   [node] graceful stop: ctr exited 0"

# --- 3. The guest's exit status, and a guest that ignores the shutdown line --------------
probe_case() {
    local mode=$1 want=$2 status=0
    run "$runtime_node/punk-microvm" "probe-$mode" "probe-$mode" --cni > "$out/probe-$mode.console" 2>&1 || status=$?
    [ "$status" = "$want" ] || { cat "$out/probe-$mode.console"; fail "probe-$mode: ctr exited $status, expected $want"; }
    gone "probe-$mode"
    echo "ok   [exit] probe-$mode: ctr exited $status"
}
probe_case exit-0 0
probe_case exit-3 3
probe_case panic 255

run "$runtime_node/punk-microvm" probe-wait probe-wait --cni > "$out/probe-wait.console" 2>&1 &
ctr_pid=$!
for _ in $(seq 60); do grep -q 'boot-probe: mode=wait' "$out/probe-wait.console" && break; sleep 0.5; done
sudo ctr -n "$ns" task kill probe-wait
sleep 3
kill -0 "$ctr_pid" 2>/dev/null || { cat "$out/probe-wait.console"; fail "probe-wait stopped on the first SIGTERM"; }
grep -q 'asking the guest to stop' "$out/probe-wait.console" || fail "no shutdown line for probe-wait"
stop probe-wait 143
gone probe-wait
echo "ok   [shutdown] a guest that ignores the shutdown line stops on the second SIGTERM: 143"

# --- 4. Refusals -------------------------------------------------------------------------
refused() {
    local name=$1 want=$2 status=0
    shift 2
    run "$@" > "$out/$name.console" 2>&1 || status=$?
    [ "$status" != 0 ] || fail "$name: ctr succeeded, expected a refusal"
    grep -q -- "$want" "$out/$name.console" ||
        { cat "$out/$name.console"; fail "$name: the refusal does not say \"$want\""; }
    sudo ctr -n "$ns" containers rm "$name" > /dev/null 2>&1 || true
    gone "$name"
    echo "ok   [refuse] $name: $want"
}
refused future 'contract version 2' "$runtime_node/punk-microvm" future future --cni
refused host-net 'host networking is not supported' "$runtime_node/punk-microvm" host-net probe-exit-0 --net-host

cleanup
trap - EXIT
echo "--- runtime calls made by the shim (global flags removed)"
sed 's/^--root [^ ]* --log [^ ]* --log-format [^ ]* //' "$out/calls.log" | tee "$out/calls-short.log"
echo "microvm: all checks passed"
