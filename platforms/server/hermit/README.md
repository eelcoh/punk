# Postgres on Hermit: patched crates

A server on punk's server platform with Postgres (`punk-server-postgres`)
also runs as a [Hermit](https://hermit-os.org) unikernel. The Postgres
driver (`postgres`, `tokio-postgres`) and TLS (`rustls` with `ring`) need four
crates that don't build for, or don't work on, `x86_64-unknown-hermit` as
they are on crates.io. `vendor/` has those four, each as on crates.io with
only what Hermit needs added. On other targets they are the same as on
crates.io.

An app's crate uses them with `[patch.crates-io]` (`punk new server` writes
that section):

```toml
[patch.crates-io]
ring = { path = ".../platforms/server/hermit/vendor/ring" }
socket2 = { path = ".../platforms/server/hermit/vendor/socket2" }
tokio = { path = ".../platforms/server/hermit/vendor/tokio" }
whoami = { path = ".../platforms/server/hermit/vendor/whoami" }
```

| crate   | version | what changed for Hermit |
|---------|---------|-------------------------|
| ring    | 0.17.14 | `build.rs`: x86-64 Hermit gets the ELF assembly, as Linux (same ABI); its C is built without `-fstack-protector` (Hermit has no `__stack_chk_fail`) |
| socket2 | 0.6.5   | Hermit is built like WASI preview 2: the `sys/unix.rs` code on Hermit's `libc`, without the options Hermit doesn't have; the types and constants its `libc` lacks are defined in `sys/unix.rs` (the kernel answers them with EINVAL); `fcntl` with its third argument |
| tokio   | 1.54.1  | the `std::os::fd` traits for `TcpStream`, `TcpListener` and `TcpSocket` on Hermit; `libc` on Hermit; a connect checks the peer instead of `SO_ERROR`, which Hermit's kernel doesn't have; `lookup_host` queries `AF_INET` directly (Hermit 0.13.2 has no IPv6 and its `getaddrinfo(AF_UNSPEC)` aborts before querying `A` when `AAAA` returns NODATA). The `hermit-nonblocking-poll` feature samples readiness without blocking in Hermit’s poll syscall and sleeps briefly between empty polls. Only the Mongo shortener enables this feature |
| whoami  | 2.1.3   | `OsStringExt` from `std::os::hermit` |

Besides these, `punk-server-postgres` turns TCP keepalive off on Hermit:
the kernel only knows `TCP_NODELAY`, and asking for keepalive would fail the
connection.

To see the changes: `diff -r` a crate here against the same version from
crates.io (`~/.cargo/registry/src/*/<crate>-<version>`).

## Updating

When the lock file of an app wants a newer version of one of these, copy the
new version from crates.io over the old one and apply the same changes; then
run `cargo ambit report` and `cargo ambit check` in this directory (to update
`cackle.toml` and `attack-surface.md`), `sh test/hermit.sh` (the tutorial's
notes API, booted in QEMU against Postgres), and the server tests. Each change
is small enough to offer upstream; once a crate supports Hermit there, it
leaves `vendor/`.

## The Hermit kernel (`vendor/hermit-rs`)

`vendor/hermit-rs` is `hermit-rs` at tag `hermit-0.13.2`: the `hermit` crate
and its `kernel` (commit `f510614`), as on GitHub, plus two patches: one so a
stack overflow in a request ends only that request
([ADR 0011, Hermit amendment](../../../docs/adr/0011-linux-request-stack-overflow.md#amendment-hermit-x86-64)),
and one so the guest can read its serial console without PCI (see below).
Apps use it with a second patch section (`punk new server` writes it):

```toml
[patch."https://github.com/hermit-os/hermit-rs.git"]
hermit = { path = ".../platforms/server/hermit/vendor/hermit-rs/hermit" }
```

The `hermit` crate's `build.rs` builds the kernel from the `kernel` directory
next to it, so no environment variable is needed. The patch (x86-64 only):

- `kernel/src/syscalls/stack_guard.rs` (new): `sys_alloc_guarded_stack` maps
  a stack with reserved, never-mapped address space below it, and
  `sys_set_stack_fault_hook` registers one hook for page faults.
- `kernel/src/syscalls/mod.rs`: the module.
- `kernel/src/arch/x86_64/mm/paging.rs`: the `#PF` handler asks the hook
  first, for faults in ring-0 code, and resumes the task at the `rip`/`rsp`
  the hook returns. Otherwise it logs and aborts the task, as before.

ambit-roc (`roc/abi` in eelcoh/ambit) uses both for the request stacks.

The serial-input patch (x86-64): upstream installs the COM1 interrupt handler
(IRQ 4) only in the PCI interrupt table, so a kernel built without `pci`, as
for Firecracker, never fills the stdin buffer. The microVM runtime asks the
guest to stop by writing a line to its serial input
([ADR 0020, one runtime](../../../docs/adr/0020-microvm-deployment.md)), so:

- `kernel/src/arch/x86_64/kernel/serial.rs`: `get_serial_handler` no longer
  needs `pci`, and its handler reads every byte the UART holds. Firecracker's
  UART raises the interrupt once per chunk of input and clears it on the first
  read, so upstream's one byte per interrupt lost the rest of the line.
- `kernel/src/drivers/mmio.rs`: the MMIO interrupt table registers it too.
`test/hermit-stack.sh` checks the result in QEMU (CI) and, with
`HERMIT_STACK_VMM=firecracker`, under Firecracker with loader v0.5.8 (the
weekly `hermit-stack` guest of `microvm-spike.yml`). To see the patch, diff
`kernel/` against `hermit-os/kernel` at `f510614`. When moving to a newer
Hermit, copy its `hermit` and `kernel` over these, re-apply both patches, and
run `sh test/hermit-stack.sh` and `sh test/hermit.sh`, and the `hermit-stack`
guest of the microVM workflow. Also check in the new
`paging.rs` that the `#PF` handler still calls the hook before anything that
can switch tasks: the hook reads the interrupted task's TLS (`fs`).

## What doesn't work yet on Hermit

- `sslrootcert=<file>`: a unikernel has no files, so embed custom CA PEM
  certificate(s) into the image at build time via `ca.pem` next to `punk.toml`
  or `DATABASE_CA` (base64-encoded PEM), which replaces the bundled
  `webpki-roots` ([ADR 0019](../../../docs/adr/0019-hermit-database-ca.md)).
  Without a custom CA, TLS verifies against Mozilla's bundled roots
  (`webpki-roots`), and host names are resolved through Hermit's DNS (`dns`
  kernel feature, covered with TLS verification in `test/hermit.sh`).
- Postgres client certificates (mTLS): `DATABASE_CLIENT_CERT` and
  `DATABASE_CLIENT_KEY` (base64 PEM) come through the secret bundle
  ([ADR 0026](../../../docs/adr/0026-hermit-secret-channel.md), #195), and are
  covered in `test/hermit.sh` against a proxy that requires a client
  certificate.

## MongoDB on Hermit

The [Mongo shortener](../../../examples/shortener-mongo/) builds with
`sh examples/shortener-mongo/.punk/host/unikernel.sh`. Set `MONGO_URL` to a
`mongodb://` replica-set URI reachable from the guest and set
`MONGO_DATABASE` if the default `shortener` database is unsuitable.
Use TLS in deployment. QEMU CI uses `tls=false` for its private test
replica set. Hermit rejects `mongodb+srv://` at startup.

The example adds the vendored [MongoDB 3.10.2 patches](vendor/mongodb/PATCHES.md)
and enables the Hermit-only Tokio I/O feature described above. The Hermit
CI job exercises schema setup, link creation, redirect and transactional
removal against a MongoDB replica set.
