# ADR 0020: MicroVM Deployment for punk-lang Servers

- **Status**: Spike draft. Deployment decision pending boot measurements and Eelco's acceptance.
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
`ctr run --runtime` names a shim executable. A bare HTTP server or an
executable implementing only the OCI lifecycle CLI cannot satisfy that
protocol. Kubernetes reaches a configured runtime through a CRI handler
selected by RuntimeClass. [OCI Image Specification](https://github.com/opencontainers/image-spec) · [OCI Runtime Specification](https://github.com/opencontainers/runtime-spec) · [containerd Runtime v2](https://github.com/containerd/containerd/blob/main/docs/runtime-v2.md) · [Kubernetes RuntimeClass](https://kubernetes.io/docs/concepts/containers/runtime-class/)

## Options considered

| Option | App artifact and isolation | TLS, DNS and secrets | OCI and Kubernetes | License, maturity and ambit impact | Shortener boot and memory |
| --- | --- | --- | --- | --- | --- |
| Hermit + Firecracker | Rebuild for Hermit and link the app with the kernel. Firecracker would supply the KVM boundary. Prove a boot contract for the current two-file QEMU artifact or identify the minimum adapter. | Hermit already exercises Postgres TLS with DNS and custom roots in QEMU. Verify device and DNS behavior again under Firecracker. Client keys and other secrets require the out-of-band channel in #194. | Firecracker starts VMs through its API. A containerd shim or VM runtime integration would still need to translate image and task lifecycle into VM lifecycle. | Hermit loader MIT or Apache-2.0, Firecracker Apache-2.0. punk maintains a working QEMU path. The Firecracker boot path and a potential ambit adapter are unverified. | Pending. The Cloud host has no `/dev/kvm`. |
| libkrun + crun | Use the Linux executable and its root filesystem in a Linux guest. libkrun supplies the VMM and crun the OCI runtime layer. | Reuses the Linux host's TLS configuration. Verify DNS, endpoint reachability, and credential injection through the chosen backend. Keep private keys out of the image and runtime command line. | crun supports the krun backend. Verify the combination with the installed containerd shim and CRI handler before exposing a RuntimeClass. | libkrun Apache-2.0. Existing crun and Podman integration is a starting point. The spike can use the current ambit Linux host API. | Pending. Compare on the same KVM host as Firecracker. |
| Unikraft | KraftKit packages applications for a configurable Unikraft guest. Binary compatibility depends on the Linux syscall surface and guest configuration. Verify the current static executable, including startup and allocator behavior. | Verify Linux-compatible socket and resolver behavior. Test the identical Rust TLS workload and identify a runtime credential input supported by the selected backend. | KraftKit offers OCI packaging. Confirm which runtime consumes the resulting artifact and how its networking, logs and probes map to Kubernetes. | BSD-3-Clause core with per-library licenses, BSD-3-Clause KraftKit. Existing tooling, with additional guest configuration and a compatibility audit for the ambit Linux host. | Unmeasured. |
| Nanos | OPS packages a Linux ELF with a Nanos kernel. Verify unsupported syscalls and original host security controls against this guest. Use a VM boundary. | Verify the actual static binary against a DNS name and custom CA. Test a runtime secret source and inspect the resulting image and VM configuration for copied values. | OPS builds VM images. OCI distribution and a containerd or CRI runtime path are separate integration work for this spike. | Nanos Apache-2.0, OPS MIT. Existing ELF packaging and VM tooling. Any incompatibility in the Linux host requires evidence before proposing ambit changes. | Unmeasured. Use as the second measurement candidate if libkrun is unsuitable. |

Sources for the runtime and license comparison. [Hermit loader](https://github.com/hermit-os/loader/tree/v0.5.6) · [Firecracker host requirements](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md) · [libkrun](https://github.com/containers/libkrun) · [crun krun backend](https://github.com/containers/crun/blob/main/krun.1.md) · [Unikraft license](https://github.com/unikraft/unikraft/blob/staging/COPYING.md) · [KraftKit](https://github.com/unikraft/kraftkit) · [Nanos](https://github.com/nanovms/nanos) · [OPS](https://github.com/nanovms/ops)

## Proposed decision

Keep Hermit as the existing unikernel target. Test the Linux executable with
libkrun and crun first for the OCI deployment path. That path can reuse the
existing Linux host and OCI packaging, with isolation provided by the guest
VM. Adopt it only if the shortener runs with its database and the CRI path
preserves the task lifecycle. Compare it with a measured Hermit + Firecracker
boot before selecting the deployment default.

Test the one-binary design separately as a Runtime v2 shim proof. A binary
installed on the containerd host would dispatch between the shim entry
point and the existing app entry point. The shim would own the task state
and run the workload through a guest backend. A binary running inside a VM
would still be a separate execution instance. A Kubernetes node would need to
install and configure its shim before scheduling it via RuntimeClass.

A provisional ambit API would be a host-side library entry point accepting
shim bootstrap settings and a backend that can create, start, inspect,
signal, wait for and delete one VM-backed task. Caller code would supply the
app artifact and explicitly authorized guest configuration. The backend
would report process termination, relay output and clean up resources after
exit or failed startup. Prove one HTTP request and orderly shutdown before
expanding the interface. Any new ambit crate or API requires a separate ambit
issue and Eelco's approval.

If both proofs succeed, settle the build command in the accepted ADR.
`punk build --target firecracker` could produce a boot artifact and VM
configuration. OCI packaging can continue to build the Linux application image
while the node's runtime handler provides VM isolation. Review generated
network and storage settings against `punk.toml` and `capabilities.json`
before allowing them to configure a VM.

## Consequences

- Record the host CPU, guest memory allocation, vCPU count, runtime versions,
  artifact digest and database placement. Hold these constant across runs
  where possible. Measure ten fresh starts from runtime launch to the first
  successful `GET /stats` against the same Mongo replica set. Record median
  and maximum startup latency, peak host RSS of the VMM and its workload
  helpers, and configured guest memory separately.
- Exercise a write and redirect via `POST /links` and the resulting short
  URL. Repeat against a DNS name and a database TLS certificate issued by a
  test CA. Check startup error handling and that the credential value stays
  out of VM arguments, images and logs.
- For the containerd proof, establish that `ctr` can start the app through
  the chosen task protocol, route a request to it, capture its logs, stop it
  and remove its task and VM resources. Record separately whether CRI can
  select the same path via RuntimeClass.
- The Firecracker and libkrun measurements and the containerd proof remain
  pending. The selected Cloud environment exposes no `/dev/kvm`.
  [#8](https://github.com/eelcoh/punk/issues/8) tracks the boot-contract
  and shim questions. Eelco's acceptance is required before implementation.
