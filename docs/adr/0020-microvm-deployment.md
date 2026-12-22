# ADR 0020: MicroVM Deployment for punk-lang Servers

- **Status**: Accepted (2026-12-12). Hermit + Firecracker is the primary candidate. The amendment below on deployment scope makes it the only microVM route and no longer waits for the libkrun + crun baseline.
- **Amended**: Two deployment routes (proposed 2026-12-22), see [Amendment: two deployment routes](#amendment-two-deployment-routes)
- **Amended**: One runtime in the app binary (accepted 2026-12-17, [#274](https://github.com/eelcoh/punk/issues/274)), see [Amendment: one runtime in the app binary](#amendment-one-runtime-in-the-app-binary)
- **Amended**: Guest exit status under Firecracker (accepted 2026-12-17, [#234](https://github.com/eelcoh/punk/issues/234)), see [Amendment: guest exit status](#amendment-guest-exit-status)
- **Context**: [#8](https://github.com/eelcoh/punk/issues/8), [Postgres and Mongo container smoke tests](../../test/container.sh), [Hermit Mongo smoke test](../../test/hermit-mongo.sh), [Hermit secret channel](https://github.com/eelcoh/punk/issues/194)

## Context

The same shortener runs on Linux as a static executable and on Hermit as a
separately built unikernel. The current Hermit launcher gives QEMU the loader
as its kernel and the app as its initrd. The Linux build already ships in
an OCI image based on distroless static. The open question is which runtime
can provide VM isolation for an OCI deployment and whether the app executable
can also serve as its own runtime entry point.

The OCI Image Specification defines the manifest, configuration and layers
a registry serves. A registry still needs those objects when the app is the
only file in a layer. The OCI Runtime Specification defines a bundle and
container lifecycle. Containerd Runtime v2 adds a separate shim protocol
for task creation, I/O, signals, exit status and cleanup. An absolute path in
`ctr run --runtime` names a shim executable. The existing `containerd-shim-runc-v2` can
delegate the OCI runtime CLI to an executable configured as its
`BinaryName`. In that setup the app binary implements the CLI and the
shim speaks Runtime v2. Kubernetes reaches a configured runtime through a CRI handler
selected by RuntimeClass. [OCI Image Specification](https://github.com/opencontainers/image-spec) · [OCI Runtime Specification](https://github.com/opencontainers/runtime-spec) · [containerd Runtime v2](https://github.com/containerd/containerd/blob/main/docs/runtime-v2.md) · [Kubernetes RuntimeClass](https://kubernetes.io/docs/concepts/containers/runtime-class/)

## Options considered

| Option | App artifact and isolation | TLS, DNS and secrets | OCI and Kubernetes | License, maturity and ambit impact | Shortener boot and memory |
| --- | --- | --- | --- | --- | --- |
| Hermit + Firecracker | Rebuild for Hermit and link the app with the kernel. Firecracker would supply the KVM boundary. Use the current Hermit boot path as the baseline. If Firecracker needs an adapter, use hermit-loader or Hermit’s Firecracker support and identify the adapter in the results. | Hermit already exercises Postgres TLS with DNS and custom roots in QEMU. Verify device and DNS behavior again under Firecracker. Firecracker’s MMDS is a candidate for the out-of-band secret channel in #194. | Firecracker starts VMs through its API. A containerd shim or VM runtime integration would still need to translate image and task lifecycle into VM lifecycle. | Hermit loader MIT or Apache-2.0, Firecracker Apache-2.0. punk maintains a working QEMU path. The Firecracker boot path is verified with the v0.5.8 loader. The ambit adapter is still proposed. | 10 successful boots on GitHub Actions KVM. Median 1,110.24 ms to HTTP 200 on `/stats`, peak VMM RSS 39,932–40,020 KiB. |
| libkrun + crun | Use the Linux executable and its root filesystem in a Linux guest. libkrun supplies the VMM and crun the OCI runtime layer. | Reuses the Linux host's TLS configuration. Verify DNS, endpoint reachability, and credential injection through the chosen backend. Keep private keys out of the image and runtime command line. | crun supports the krun backend. Verify the combination with the installed containerd shim and CRI handler before exposing a RuntimeClass. | libkrun Apache-2.0. Existing crun and Podman integration is a starting point. The spike can use the current ambit Linux host API. | Pending. Compare on the same KVM host as Firecracker. |
| Unikraft | KraftKit packages applications for a configurable Unikraft guest. Binary compatibility depends on the Linux syscall surface and guest configuration. Verify the current static executable, including startup and allocator behavior. | Verify Linux-compatible socket and resolver behavior. Test the identical Rust TLS workload and identify a runtime credential input supported by the selected backend. | KraftKit offers OCI packaging. Confirm which runtime consumes the resulting artifact and how its networking, logs and probes map to Kubernetes. | BSD-3-Clause core with per-library licenses, BSD-3-Clause KraftKit. Existing tooling, with additional guest configuration and a compatibility audit for the ambit Linux host. | Unmeasured. |
| Nanos | OPS packages a Linux ELF with a Nanos kernel. Verify unsupported syscalls and original host security controls against this guest. Use a VM boundary. | Verify the actual static binary against a DNS name and custom CA. Test a runtime secret source and inspect the resulting image and VM configuration for copied values. | OPS builds VM images. OCI distribution and a containerd or CRI runtime path are separate integration work for this spike. | Nanos Apache-2.0, OPS MIT. Existing ELF packaging and VM tooling. Any incompatibility in the Linux host requires evidence before proposing ambit changes. | Unmeasured. Use as the second measurement candidate if libkrun is unsuitable. |

Sources for the runtime and license comparison. [Hermit loader](https://github.com/hermit-os/loader/tree/v0.5.8) · [Firecracker host requirements](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md) · [Firecracker MMDS](https://github.com/firecracker-microvm/firecracker/blob/main/docs/mmds/mmds-user-guide.md) · [libkrun](https://github.com/containers/libkrun) · [crun krun backend](https://github.com/containers/crun/blob/main/krun.1.md) · [Unikraft license](https://github.com/unikraft/unikraft/blob/staging/COPYING.md) · [KraftKit](https://github.com/unikraft/kraftkit) · [Nanos](https://github.com/nanovms/nanos) · [OPS](https://github.com/nanovms/ops)

## Firecracker boot attempts

The runner verified KVM API version 12. Hermit loader v0.5.6
parsed and loaded the existing shortener ELF and entered the Hermit kernel.
With the QEMU guest profile (ACPI and PCI) and Firecracker's PCI option,
the VMM then reported an unexpected vCPU shutdown before the first HTTP
response. The comparison build keeps the same app and uses Hermit's
virtio-MMIO driver with ACPI and PCI disabled. Firecracker exposed the
network device over virtio-MMIO, and the loader again entered the Hermit
kernel. The VMM reported the same vCPU shutdown before any kernel console
output or HTTP response. Both attempts ended before a boot-to-response or
peak VMM RSS measurement could be taken.

A standalone Hermit 0.13.2 guest with no application dependencies or
virtual network device built successfully and reproduced the same vCPU
shutdown before it printed its readiness marker. The shortener and its
network setup are therefore unnecessary to reproduce the symptom.
Firecracker v1.15.0 reproduced the shutdown with the same loader.

The v0.5.6 console showed reserved E820 memory in the range passed to
the kernel as available. Hermit loader v0.5.8 corrects the Linux boot
path's memory map and reserves the loader's own pages. With the new
loader and Firecracker v1.18.0, the unchanged minimal guest printed
its readiness marker and reported guest exit status 0. Firecracker
itself returned 1 when the guest shut down, a separate behavior also
observed by the upstream loader fix. The same guest ELF also printed
its marker under QEMU/KVM using the v0.5.6 Multiboot loader.
QEMU keeps its verified Multiboot path. The v0.5.8 fix applies to
Firecracker's Linux boot path, and updating the QEMU loader would
require separately validating the scaffold's source build and pins.
[Firecracker and QEMU comparison](https://github.com/eelcoh/punk/actions/runs/49024101068)
[Loader fix](https://github.com/hermit-os/loader/pull/650) · [Firecracker v1.15 test](https://github.com/eelcoh/punk/actions/runs/49023902558) · [Fixed-loader run](https://github.com/eelcoh/punk/actions/runs/49024004825)
[Minimal guest run](https://github.com/eelcoh/punk/actions/runs/49021379283)
[First boot run](https://github.com/eelcoh/punk/actions/runs/49003606091) · [Serial log artifact](https://github.com/eelcoh/punk/actions/runs/49003606091/artifacts/16628888899) · [MMIO boot run](https://github.com/eelcoh/punk/actions/runs/49016554410)

## Shortener measurement

The Mongo shortener returned HTTP 200 on `/stats` in all ten fresh
Firecracker v1.18.0 boots with Hermit loader v0.5.8, one vCPU, 256 MiB
assigned to the guest and the virtio-MMIO network profile. Each boot
used a fresh MAC and IP with a static DHCP reservation. The time from VMM
launch to the first successful response includes guest startup, DHCP and
connecting to Mongo. It ranged from 1,108.49 to 1,111.62 ms, with a median
of 1,110.24 ms. Peak VMM RSS sampled at the response ranged from 39,932
to 40,020 KiB. The runner restores KVM access when it is lost between
launches, before the next timer starts.
[Controlled benchmark run](https://github.com/eelcoh/punk/actions/runs/49035618237) · [Raw samples](https://github.com/eelcoh/punk/actions/runs/49035618237/artifacts/16642749499)

The earlier run reused the MAC and IP. Its first start took 1,099.62 ms
and the following nine took 2,453–2,467 ms. The delay disappeared with
fresh network identities and explicit DHCP reservations. The comparison
does not isolate DHCP lease reuse from other reused network state.
[Original benchmark run](https://github.com/eelcoh/punk/actions/runs/49025065108)

## Proposed decision

Evaluate Hermit + Firecracker as the primary deployment candidate,
pending a measured libkrun + crun baseline. This proposal selects a
candidate to evaluate and leaves the deployment default open. Hermit links the
application into a smaller guest with a reduced kernel surface. Libkrun
reuses the existing Linux executable and OCI packaging and brings a Linux
guest kernel. Keep the existing QEMU deployment available (superseded by
[the amendment "two deployment routes"](#amendment-two-deployment-routes),
as is the open default). Select a default
after measuring both candidates and verifying their database and lifecycle
behavior. Eelco decides at ADR acceptance.

For the one-binary proof, use `containerd-shim-runc-v2` with its
`BinaryName` pointing to the app executable. The executable dispatches
between app mode and the OCI runtime CLI commands `create`, `start`,
`state`, `kill` and `delete`. Compare with libkrun-enabled crun behind
the same shim. A later option is to implement Runtime v2 directly, which
would remove the runc-style shim process and give the binary direct control
over log delivery and exit status.

The provisional adapter belongs in `ambit-roc`, as the microVM backend of
the ambit server platform described in [ADR 0023](0023-ambit-roc-platforms.md).
It would accept OCI CLI arguments and a backend that can create, start,
inspect, signal and delete a VM-backed task. Caller code
would supply the app artifact and explicitly authorized guest configuration.
The backend would persist task state across CLI invocations and clean up
resources after exit or failed startup. Verify an HTTP request, exit status,
log delivery and orderly shutdown through the existing shim before
expanding the interface. Firecracker v1.18 reports exit 1 even when
the minimal guest reports exit 0. The adapter needs a verified way to
distinguish a clean guest exit from VMM failure and carry the guest's
status through the shim. Changes to `ambit-roc` require a separate ambit
issue and Eelco's approval. Ambit core keeps its existing API.

If both proofs succeed, settle the build command in the accepted ADR.
`punk build --target firecracker` could produce a boot artifact and VM
configuration. OCI packaging can continue to build the Linux application image
while the node's runtime handler provides VM isolation. Review generated
network and storage settings against `punk.toml` and `capabilities.json`
before allowing them to configure a VM.

## Consequences

- Register a `workflow_dispatch`-only GitHub Actions workflow on
  `ubuntu-latest`. The [runner check](https://github.com/eelcoh/punk/pull/229)
  verifies the pinned Firecracker release and records whether `/dev/kvm`
  is usable. Extend it to boot both variants and upload the measurements
  as an artifact. If the runner lacks KVM, record QEMU/TCG measurements as a
  relative comparison only and label them as unrepresentative of KVM.
- Record the host CPU, guest memory allocation, vCPU count, runtime versions,
  artifact digest and database placement. Hold these constant across runs
  where possible. Measure ten fresh starts from runtime launch to the first
  successful `GET /stats` against the same Mongo replica set. Record median
  and maximum startup latency, peak host RSS of the VMM and helpers,
  configured guest memory, deployment artifact size and guest kernel size.
  If a Hermit boot adapter is needed, identify it and record its size and
  boot-time contribution where measurable. Direct boot remains open if the
  adapter is required.
- Exercise a write and redirect via `POST /links` and the resulting short
  URL. Repeat against a DNS name and a database TLS certificate issued by a
  test CA. Check startup error handling and that the credential value stays
  out of VM arguments, images and logs.
- For the containerd proof, establish that `ctr` can start the app through
  the existing shim, route a request to it, capture its logs, stop it and
  remove its task and VM resources. Verify that the OCI `create --pid-file`
  names the VMM process supervised by the shim. Check that the app's exit
  status reaches the shim through that process and that SIGTERM requests
  orderly guest shutdown. Record separately whether CRI can select the
  same path via RuntimeClass.
- The Firecracker and libkrun measurements and the containerd proof remain
  pending. Eelco's acceptance is required before implementation.

## Amendment: guest exit status

**Problem.** Firecracker v1.18 exits 1 when a Hermit guest shuts down,
whatever status the guest exited with, and also exits 1 when the VMM itself
fails, for example on a kernel path it cannot open. The adapter and the shim
cannot read the app's exit status from the VMM process's status.

**Options** (from #234):

- (a) A serial-console exit report that the host parses.
- (b) vsock: the guest sends its status to a host socket before it stops.
  This needs a vsock device, a host listener and code in the guest's exit
  path, and an abrupt death sends nothing, so it still needs (a)'s
  fail-closed rule.
- (c) Firecracker's metrics or API. Neither carries a guest status. The log
  only says that the vCPU stopped with exit reason `Shutdown`.
- (d) A kernel exit path that Firecracker reports, such as a write to an
  I/O port. Hermit already writes QEMU's `isa-debug-exit` port, but
  Firecracker has no device there and only logs a failed I/O write at debug
  level. Carrying the status that way needs a patched Firecracker or a Hermit
  kernel change.

**Decision.** Use (a), with the report that Hermit's kernel already writes.
On every exit path, Hermit 0.13.2's shutdown prints `exit status N` on the
serial console directly, not through the logger, and then stops the vCPU with
a triple fault. Upstream marks that line as "a stable message used for
detecting exit codes for different hypervisors". That covers a return from `main`, `exit(N)`, a Rust panic
(which aborts, N = -1) and a kernel panic (N = 1). No Hermit, loader or
Firecracker change is needed.

The host counts the guest's status only when all of these hold, and treats
anything else as a failure (fail closed):

1. Firecracker's log, written to its own file with `--log-path` and never read
   from the console, says that the vCPU stopped with exit reason `Shutdown`.
2. The serial console has exactly one line that is exactly `exit status N`.
3. That line is the console's last non-empty line.

The status then becomes `N mod 256`, as for a process, so an abort reads as
255. Without a valid report the verdict is `guest-failed` if the guest wrote
anything to the console or its vCPU shut down, otherwise `vmm-failed`. Both report status 1 and the
reason, so a crash never looks like a clean stop. A guest that hangs is a
timeout for the adapter, not an exit.

Only a whole console line counts. A punk server's own output goes through
`Log`, which prefixes a timestamp and escapes newlines, so an app cannot
print a bare `exit status 0`. A forged line followed by a real exit gives two
reports, which fails. Rule 3 also fails closed when more vCPUs interleave
output after the report. That costs a false failure, never a false success.

**Proof.** [`test/firecracker-exit.py`](../../test/firecracker-exit.py) holds
the classifier and its self-test, which runs on recorded console and log text.
The microVM spike workflow's `exit-status` guest boots
[`test/hermit-boot-probe`](../../test/hermit-boot-probe/main.rs) under
Firecracker v1.18.0 with Hermit loader v0.5.8 and checks four cases: exit 0,
`exit(3)`, a Rust panic (255) and a missing kernel (`vmm-failed`).
In the [exit-status run](https://github.com/eelcoh/punk/actions/runs/49915686709), Firecracker
exited 1 in all four cases, and the classifier reported 0, 3, 255 and
`vmm-failed`.

**Consequences.** The containerd adapter (#233) takes the app's exit status
from this verdict, not from Firecracker's exit status, and ports the
classifier next to the VMM supervision in `ambit-roc`. If a Hermit upgrade
changes the shutdown message, or a Firecracker upgrade changes the log line
for a vCPU `Shutdown` (matched as logged by the pinned v1.18.0), the check
above fails rather than reporting success. Re-run the `exit-status` guest after
any Hermit or Firecracker bump. The proof boots one vCPU. With more, another
core's output can follow the report and give a false failure, so #233 runs the
exit cases with the vCPU count a real server gets.

## containerd proof (#233)

A spike runtime, [`test/firecracker-oci`](https://github.com/eelcoh/punk/blob/b48c7cc1c47c9484cbeb5a36e8452d51a0ae27c9/test/firecracker-oci/main.rs) (removed by #274),
runs a Hermit guest under Firecracker through the unchanged
`containerd-shim-runc-v2`, with its `BinaryName` (`ctr run --runc-binary`)
pointing at the spike. The spike is a separate binary. ADR 0023 puts the
adapter in `ambit-roc`, linked into the app binary. The spike already
dispatches on the runtime verbs, but its app mode only reports that it isn't
implemented. It implements the runc CLI subset that the shim calls and
refuses everything else, logging it.

- **Task process.** `create` starts a supervisor and writes its pid to
  `--pid-file`. The shim, a subreaper, adopts it. The supervisor waits on a
  FIFO until `start` and then runs Firecracker. It copies the guest console to
  its stdout, which is the task's log, and exits with the guest's status
  under the rule in the amendment above. Firecracker's own exit status is
  never used.
- **Signals.** `kill` signals the supervisor. The supervisor stops
  Firecracker (SIGTERM, then SIGKILL after 5 s) and exits 128 + signal when the
  guest reported no status. Firecracker dies with the supervisor
  (`PR_SET_PDEATHSIG`).
- **Settings.** Host settings, meaning the tap device and the guest MAC, come
  from a file next to the runtime, never from the image. Firecracker is the
  file next to the runtime. From the bundle the spike takes only the guest
  (`process.args[0]`) and the loader (`/hermit-loader`), both of which must
  resolve inside the rootfs, plus `process.env` as Hermit `env=` boot
  arguments. A terminal, `--console-socket` and `--preserve-fds` are refused.

The [containerd run](https://github.com/eelcoh/punk/actions/runs/50000788782)
used containerd and the runc-v2 shim v2.4.2, Firecracker v1.18.0 and Hermit
loader v0.5.8 on the KVM runner. It checked the following:

- `GET /hello` on the guest (`test/hermit-stack/Main.punk` as a fresh
  `punk new server`) answered 200 over a tap with DHCP.
- The guest console, including the app's `listens on` line, reached `ctr`'s
  stdout through the shim.
- `ctr task kill` (SIGTERM) stopped the task, and `ctr run` exited 143.
- Afterwards the task, the container, the runtime state and the Firecracker
  process were all gone.
- The probe guest's own status reached `ctr run`: 0, 3 for `exit(3)`, and 255
  for a Rust panic.

The shim called only these runtime verbs:

| verb | flags |
|---|---|
| global | `--root`, `--log`, `--log-format json` |
| `create` | `--bundle`, `--pid-file` |
| `start` | none |
| `kill` | the signal as a number (`15`) |
| `delete` | none, then again with `--force` |

The second `delete --force` comes after the state is already gone. It gets
runc's "does not exist" error, which the shim accepts. The shim never called
`state`.

**Open points for the `ambit-roc` adapter**

1. Link it into the app binary as the one-binary design says. This needs an
   ambit issue and Eelco's approval.
2. Graceful guest shutdown. SIGTERM stops the VMM at once, so the app gets
   no chance to drain requests. The Firecracker build of the guest has no
   `acpi` feature, and Firecracker's `SendCtrlAltDel` (an i8042 key press,
   API mode only) reaches no handler in Hermit that we know of. Options are
   a shutdown request over the network or vsock, ACPI in the guest, or a
   Hermit change. Check each before choosing.
3. Network setup per task. The spike uses one fixed tap and MAC from the
   host file. A real runtime takes the task's network namespace (CNI) and
   creates its tap there.
4. CRI. Whether a Kubernetes RuntimeClass can select the same path is still
   unchecked.
5. Environment. The spike passes `process.env` as `env=` boot arguments,
   which end up in Firecracker's config file and can show up in the guest
   kernel's log. The adapter must pass only non-secret settings that way.
   Secrets go through MMDS v2 as [ADR 0026](0026-hermit-secret-channel.md)
   decides, cleared after startup. It is still open which env entries count
   as secrets: all of them, or a marked set.
6. Rootfs. The spike follows `root.path` from `config.json`, which containerd
   writes. Like runc, the adapter should require the rootfs to be inside the
   bundle.

## Amendment: one runtime in the app binary

- **Status**: Accepted (2026-12-17, #274, option B). Eelco chose the direction on 2026-12-17: the
  runtime moves into the app binary through `ambit-roc`. This amendment
  records the details and answers the open points of the containerd proof.
- **Context**: [#274](https://github.com/eelcoh/punk/issues/274), the
  containerd proof above (#233), [ADR 0023](0023-ambit-roc-platforms.md)
  (`ambit-roc`), [ADR 0026](0026-hermit-secret-channel.md) (secrets on
  Firecracker through MMDS v2)

### Decision

1. **Where it lives.** The OCI runtime becomes a module of `ambit-roc`'s
   server platform (the microVM backend of ADR 0023, decision 8). It holds the
   runc CLI subset, the task state, the supervisor and Firecracker control. It
   uses ambit core only through its existing API. If it needs anything new
   from ambit core, the work stops and that goes to Eelco first.
2. **One binary.** Every punk server's Linux host build carries the runtime.
   When the runc-v2 shim calls it with runc's global flags and one of
   `create`, `start`, `state`, `kill` or `delete`, it acts as the runtime.
   Called any other way, it is the app, as today. The spike's trust boundary
   carries over unchanged:
   - host settings and the Firecracker binary come from the node, never from
     the image;
   - the guest and loader must resolve inside the rootfs, and the rootfs
     inside the bundle;
   - unknown verbs and flags are logged and refused;
   - a terminal and `--preserve-fds` are refused.
3. **How the node finds it.** The shim's `BinaryName` is
   a path on the node, set in containerd's runtime configuration. Kubernetes
   selects it through a `RuntimeClass`.
   - **A, one RuntimeClass per app.** Each app's own Linux binary is installed
     on the node and named in its own runtime entry. The runtime then is
     literally the app's binary. The cost: node configuration changes with
     every app and every app version.
   - **B, one `punk` RuntimeClass (recommended).** The node installs one punk
     server binary, any app's, of a punk release, and every punk app's pod
     uses that runtime. The runtime code is the same in every app binary, and
     it takes everything app-specific from the image (see 6). The app binary
     *is* the runtime, but the node needs one copy per punk release, not per
     app.
   
   Under B the node binary is a release artifact, `libexec/punk-microvm`,
   built from the same `ambit-roc` runtime code as every app binary but with
   no app and no Roc in it. It runs as root on the node, so the smaller
   trusted base matters. With A, and for local `ctr` runs, the app's own
   binary is the runtime.
   
   Eelco chose B on 2026-12-17.
3b. **Installing on a node.** Under B, a node can run punk apps once it has:
   - `libexec/punk-microvm`, the Firecracker binary and the runtime's host
     file at fixed paths;
   - a containerd runtime entry (`runtime_type = "io.containerd.runc.v2"`
     with `BinaryName` set to the `punk-microvm` path), followed by a
     containerd reload;
   - access to `/dev/kvm`;
   - a `RuntimeClass` named `punk` whose node selector matches a label on
     the KVM nodes.
   
   A privileged `punk-deploy` DaemonSet does this, as `kata-deploy` does for
   Kata: it copies the binaries from a punk release image, patches the
   containerd configuration, reloads containerd and labels the node. That
   needs root on the node, given through the DaemonSet's privileged pod, so
   installing it needs cluster-admin. It needs no SSH and no per-node root
   login. Without Kubernetes, the same steps are a script run as root.
   - Only nodes with KVM qualify: bare metal, nested virtualization, or a
     managed node pool that offers it.
   - An upgrade is a new DaemonSet image from a new release. Images built
     with older releases keep running as long as the new runtime knows
     their contract version (3a).
   - The manifests belong with the Kubernetes follow-up (see "Split out").
3a. **A versioned contract between runtime and image.** Under B, a runtime
   from one punk release serves images built with other releases. Everything
   the runtime reads from the image is a contract with a version:
   - the guest and loader paths;
   - the settings list;
   - the "secrets loaded" line;
   - the exit report;
   - the shutdown line;
   - the network boot arguments.
   
   The image carries that version, for example as a field next to the
   settings list. At `create`, the runtime refuses an image whose contract
   version it doesn't know, with an error naming both versions. It never
   guesses, so an upgrade on either side can't silently reclassify a secret
   as "other env".
4. **Graceful shutdown.** A `kill` with SIGTERM no longer stops Firecracker
   at once. The supervisor writes a shutdown line to Firecracker's stdin,
   which Firecracker feeds to the guest's serial port. Hermit already reads
   serial input as `stdin` (a COM1 interrupt handler with a buffer).
   `ambit-roc`'s Hermit backend reads `stdin` in a thread. On that line it
   stops accepting connections, lets running requests finish, and exits 0.
   The guest's exit report then gives the task status as before.
   - Only the supervisor writes the guest's stdin, and the line carries no
     data.
   - Under Kubernetes, the kubelet sends SIGTERM, waits
     `terminationGracePeriodSeconds`, then sends SIGKILL. SIGKILL ends the
     supervisor, and Firecracker dies with it (`PR_SET_PDEATHSIG`). The
     supervisor adds no timer of its own: the grace period is the
     orchestrator's.
   - A second SIGTERM, or SIGINT, stops Firecracker at once as the spike
     does.
   - When the guest exits by itself after the shutdown line, the supervisor
     still reads its exit report, so the task status is the drain result
     (0), not 143.
   - Serial input only works while Firecracker runs in the foreground with
     its stdin piped from the supervisor (no `--daemonize`). The
     implementation PR proves the path: the server drains, exits 0, and
     `ctr` reports 0. If Firecracker's stdin does not reach the guest in API
     mode, the fallback is virtio-vsock. Hermit supports it only over PCI, so
     that also needs Firecracker's `--enable-pci`. In that case the
     implementation comes back here before choosing.
5. **Networking per task.** The runtime joins the task's network namespace
   from the bundle (`linux.namespaces`, type `network`, created by CNI under
   Kubernetes). In it, the runtime:
   - creates a tap;
   - redirects traffic between the pod's interface and the tap with `tc`
     mirred, as firecracker-containerd and Kata do;
   - starts Firecracker inside that namespace.
   
   The guest takes the pod interface's IP, prefix, gateway and MAC from
   non-secret boot arguments, with a static configuration and no DHCP. The
   vendored Hermit 0.13.2 kernel already reads them at boot time:
   - `-ip`, `-mask` and `-gateway` on its command line;
   - `HERMIT_DNS1` and `HERMIT_DNS2` as `env=` arguments;
   - the MAC from Firecracker's `guest_mac`.
   
   This only works for a kernel built **without** the `dhcpv4` feature (with
   it, the kernel ignores `-ip`). So the Firecracker build drops `dhcpv4` as
   well as `acpi` and `pci`. That is a feature choice, not a kernel patch. Each
   namespace gets its own tap, so two tasks can't share one. A bundle without
   its own network namespace (host networking) is refused. The fixed
   tap/MAC host file of the spike goes away.
6. **Settings and secrets.** Nothing from `process.env` becomes a boot
   argument except a fixed list that the runtime owns: `PORT` and the
   network settings of 5. Each entry of `process.env` is handled like this:
   - **A setting the app declares, or a database URL.** It goes into MMDS v2
     as ADR 0026 decides. The runtime finds these names in the image (the
     app's `capabilities.json` / settings list next to the guest), since with
     B the runtime binary may belong to another app. The image only decides
     which of its own pod's variables it receives, never what lands in boot
     arguments or logs.
   - **Anything else.** It is dropped. It is not passed, and only its name is
     logged.
   
   The supervisor drives Firecracker through its API socket, not
   `--config-file`. It configures the VM, puts the MMDS data, starts the
   instance, and clears MMDS (`PUT /mmds {}`) once the guest prints its
   "secrets loaded" console line or after a startup timeout. That line is
   guest-controlled and is not a trust signal. An app that prints it early
   only clears its own MMDS early, which harms only itself, and the timeout
   bounds the window either way. That is the
   open MMDS-clearing item of ADR 0026. No secret value is written to disk,
   to the runtime's state or logs, to the Firecracker command line or to its
   configuration. A test greps all of those for a marker secret.
7. **Exit status.** It stays as in the amendment "guest exit status". The
   console rule moves from the spike into the runtime unchanged.

### Split out

- **Kubernetes / CRI.** Proving the same path through a `RuntimeClass` on a
  small cluster (k3s or kind with KVM on the runner) is a follow-up issue
  after the implementation. The same issue adds the `punk-deploy`
  DaemonSet and `RuntimeClass` manifests of 3b. The implementation PR keeps the `ctr` proof.

### Implementation steps

1. An `ambit-roc` PR adds the runtime module, its tests, and the Hermit
   backend's stdin shutdown. ambit core is unchanged. It merges first.
2. A punk PR re-pins ambit and makes the server host dispatch to the runtime.
   It switches `test/firecracker-oci.sh` and the `microvm-spike` containerd run
   to the app binary, and adds:
   - per-task networking under `ctr run --cni`;
   - the graceful-shutdown and secret-leak checks.
   
   It then deletes `test/firecracker-oci/`. The proof run covers HTTP, kill,
   logs, delete and exit statuses 0, 3 and panic, as in #272.

## Amendment: two deployment routes

- **Status**: Proposed (2026-12-22). Eelco chose the direction on
  2026-12-22: microVMs and ordinary Dockerfiles, for now.
- **Context**: [#8](https://github.com/eelcoh/punk/issues/8),
  [#232](https://github.com/eelcoh/punk/issues/232),
  [#278](https://github.com/eelcoh/punk/issues/278),
  [#282](https://github.com/eelcoh/punk/issues/282)

### Problem

The deployment work was heading for four shapes: a container, a Hermit guest
on Firecracker, a Hermit guest on an ordinary VM, and a "unicontainer" (a
plain OCI image that hardens itself, or boots itself as a microVM through an
embedded libkrun). Each shape needs its own handling of secrets, networking,
shutdown and exit status, its own tests and its own column in
[the security model](../security.md#per-deployment-target).

### Decision

punk-lang supports two ways to deploy a server:

1. **Container.** The ordinary Dockerfile that `punk new` generates: the
   static Linux binary in a distroless image, run by any container runtime.
2. **MicroVM.** The Hermit guest on Firecracker, started by containerd
   through the runtime in the amendment "one runtime in the app binary", and
   by Kubernetes through the single `punk` RuntimeClass (option B there).

This settles what the original decision left open:

- **Hermit + Firecracker is the microVM route.** The choice no longer waits
  for the libkrun + crun baseline, so #232 is not needed to make it.
- **Ordinary VMs are not a deployment target for now.** They may become a goal
  later. Until then punk-lang ships no disk or cloud images, and no production
  setup for QEMU or another general-purpose VMM. This replaces "Keep the existing QEMU deployment available" above.
- **QEMU stays for local use and CI.** `unikernel.sh`, the tutorial's
  unikernel chapter and the `hermit` CI job keep using it. It runs on macOS
  and without KVM, which Firecracker does not.
- **The unicontainer is shelved.** #278 is closed without a spike. Neither
  the embedded libkrun nor the self-hardening image is planned.

The container route is for clusters and hosts without KVM. The microVM route
is for nodes that have it and need the smaller kernel surface and the VM
boundary.

### Consequences

- Remaining microVM work is #282: the Kubernetes proof, node install, image
  build and hardening. It no longer depends on #232 or #278. The deployment
  line stays paused, so this amendment starts no work.
- A cluster without KVM nodes gets a container and the host kernel's
  isolation, with no VM boundary. The unicontainer would not have changed
  that, since its microVM path needed `/dev/kvm` too.
- The Hermit guest must keep working under both QEMU (PCI, loader v0.5.6) and
  Firecracker (virtio-MMIO, loader v0.5.8). A green QEMU job does not prove
  the Firecracker route.
- libkrun remains unmeasured. The comparison table keeps its row as "Pending".

### When to reopen

- Firecracker or Hermit blocks something a real app needs, for example in the
  Kubernetes proof of #282. libkrun + crun is then the first alternative to
  measure, with the method in #232.
- A real deployment has KVM exposed to its pods but cannot install a node
  runtime. That is the case the self-booting unicontainer was meant for.
- A real deployment can run neither containers nor Firecracker, only ordinary
  VMs.
