# ADR 0026: Pass Secrets to Hermit Unikernels Without the Kernel Command Line

- **Status**: Accepted (2026-12-13)
- **Context**: [#194](https://github.com/eelcoh/punk/issues/194), [#189](https://github.com/eelcoh/punk/issues/189), [#195](https://github.com/eelcoh/punk/issues/195), [ADR 0019](0019-hermit-database-ca.md), [ADR 0020](0020-microvm-deployment.md)

## Context

A Hermit unikernel has no host filesystem and no inherited process environment.
Today `unikernel.sh` and Firecracker launchers pass all runtime configuration on
the kernel command line (`-append "env=NAME=value ..."` / Firecracker
`boot_args`), which Hermit exposes through `std::env::var`. That includes every
secret the server needs:

- `DATABASE_URL` and `DATABASE_OWNER_URL` (containing Postgres role passwords),
- `MONGO_URL` (containing MongoDB credentials),
- `DATABASE_CLIENT_KEY` (a 1.7–3.2 KiB PEM private key for Postgres mTLS,
  currently refused on Hermit per [#195](https://github.com/eelcoh/punk/issues/195)),
- the app's own `SETTINGS` values (`API_KEY`, `JWT_SECRET`, and any
  `Config.secret` / `Config.signingKey` declared in `.punk/host/src/lib.rs`).

[#189](https://github.com/eelcoh/punk/issues/189) (PR #197) silenced serial
logging of boot arguments by building both Hermit (`HERMIT_LOG_LEVEL_FILTER=Warn`)
and `hermit-loader` (`LOADER_LOG=warn`) at `Warn` by default. Two problems
remain:

1. **Exposure on the host.** Anything on `-append` or `boot_args` appears in the
   host process list (`ps` / `/proc/<pid>/cmdline`), VM configuration files (such
   as Firecracker `--config-file` JSON), and orchestration manifests.
2. **Loader command-line size cap.** As measured in
   [ADR 0019](0019-hermit-database-ca.md), `hermit-loader`'s 4 KiB bootstrap
   allocator caps the entire `-append` string at roughly 800 bytes. Public CA
   certificates were moved to build-time embedding in ADR 0019, but private keys
   (`DATABASE_CLIENT_KEY` in #195) are secrets and cannot be baked into a shared
   image or passed on `-append`.

## Criteria

The chosen channel must satisfy:

1. **Never visible in host process lists, VM configs, or logs**: no secret value
   (and, where avoidable, no bootstrap token) appears in QEMU/Firecracker argv,
   config files on disk, or serial console output.
2. **Works on QEMU today** (Linux and macOS, unprivileged, CI `test/hermit.sh`
   and `test/hermit-mongo.sh`) and **compatible with Firecracker**
   ([#8](https://github.com/eelcoh/punk/issues/8),
   [ADR 0020](0020-microvm-deployment.md), virtio-MMIO without PCI/ACPI).
3. **Rotation without rebuilding the image**: the compiled unikernel ELF stays
   non-secret and reusable across environments; rotating a password, signing
   key, or client certificate private key requires restarting the VM, not
   recompiling it.
4. **Same `.punk` API everywhere**: `.punk` app code does not change; `Settings`,
   `Config.secret`, and `Config.signingKey` behave identically on Linux,
   container, and Hermit.
5. **Fail closed**: missing channel, transport failure, bad status, malformed
   payload, oversized payload, or missing required secret causes a startup error
   naming only the missing key or error class, never printing secret values.
6. **Within boundaries**: no `ambit` API change (any future `ambit-roc` microVM
   adapter integration stays separate per ADR 0020), no patch to `hermit` 0.13.2
   or `roc-lang/roc`, and no new `.punk` syntax.

## Options considered

### A. Build-time sealing

Embed secrets in `$OUT_DIR` during `cargo build` (the same way ADR 0019 embeds
`ca.pem` / `DATABASE_CA`), either plaintext or encrypted.

- *Pros*: Zero runtime channel, works identically on QEMU, Firecracker, and
  `uhyve`, no `-append` size limit, never in `ps` or logs.
- *Cons*: Plaintext embedding turns the unikernel ELF itself into a secret
  artifact (unusable in shared artifact stores, registries, or CI caches),
  forces one build per environment, and requires a full rebuild to rotate any
  credential. Encrypting the blob at build time only shifts the problem to
  delivering the decryption key at runtime.

### B. A VM monitor device channel

Deliver secrets through a virtual hardware device rather than the kernel command
line. An audit of Hermit `0.13.2` (`kernel/src/drivers/`,
`kernel/src/arch/x86_64/kernel/mmio.rs`, `kernel/src/fd/stdio.rs`), QEMU
`8.2.2`, and Firecracker `v1.18.0` ([ADR 0020](0020-microvm-deployment.md))
rules out every non-network device channel:

| Device | Hermit `0.13.2` support | QEMU (Linux + macOS, unprivileged) | Firecracker `v1.18.0` (virtio-MMIO) | Fit |
| --- | --- | --- | --- | --- |
| QEMU `fw_cfg` | None (no driver) | Supported (`-fw_cfg`) | Not supported | Fails Hermit and Firecracker. |
| `virtio-blk` | None (no block driver) | Supported | Supported | Fails Hermit (needs a new kernel block driver + framing). |
| `virtio-fs` | PCI + x86-64 MMIO (`virtio-fs`) | Needs `virtiofsd` + shared memory; unavailable on macOS QEMU | Not supported | Fails macOS QEMU and Firecracker. |
| `virtio-console` | PCI + x86-64 MMIO (`virtio-console`) | Supported | Not supported | Fails Firecracker. |
| Serial 16550A (`stdin`) | `kernel/src/fd/stdio.rs:35` **unconditionally echoes every read byte back to stdout/serial**; RX IRQ 4 is gated on `#[cfg(feature = "pci")]` | Echoes secrets to serial log | RX IRQ disabled on MMIO + echoes secrets | Fails security and Firecracker. |
| `virtio-vsock` | PCI + `transport/mmio.rs`, but **`arch/x86_64/kernel/mmio.rs` does not register `virtio-vsock`** (only `virtio-net`, `virtio-console`, `virtio-fs`) | Requires Linux `/dev/vhost-vsock` kernel module and host privileges; unavailable on macOS QEMU | Supported via host Unix socket, but Hermit `0.13.2` x86-64 MMIO cannot probe it without a kernel patch/upgrade | Fails macOS QEMU, unprivileged Linux without `/dev/vhost-vsock`, and Hermit `0.13.2` on Firecracker. |
| Firecracker MMDS v2 (`169.254.169.254`) | Works over existing `virtio-net` + TCP/HTTP (no new kernel driver) | Not built into QEMU | Native in-memory store (`PUT /mmds` via API socket), IMDSv2 session token, never on `boot_args` or disk | Native on Firecracker; already HTTP over `virtio-net`. |

No non-network VM device works across both unprivileged QEMU (Linux + macOS) and
Firecracker on unmodified Hermit `0.13.2`. Conversely, Firecracker's own
intended secret/metadata channel (MMDS v2) is already HTTP over `virtio-net`.

### C. Fetch everything at startup from a secret store

Move all configuration (secret and non-secret alike) to an HTTP/HTTPS secret
store or host agent fetched at startup over `virtio-net`.

- *Pros*: Reuses Hermit's existing `virtio-net` + TCP + `rustls` stack with no
  kernel changes; works on QEMU, Firecracker, and cloud deployments; handles
  arbitrary payload sizes (including #195 RSA/ECDSA private keys); supports
  rotation without rebuilding.
- *Cons*: Forces non-secret runtime wiring (`PORT`, `BASE_URL`,
  `MONGO_DATABASE`, or CLI arguments) through the secret store even when a
  minimal app has no secrets at all.

### D. Combination: non-secret config on `-append`, secrets over one startup HTTP channel (proposed)

Keep non-secret, short configuration (`PORT`, `BASE_URL`, `MONGO_DATABASE`, and
the channel URL `PUNK_SECRETS_URL`) on the kernel command line, and deliver all
secrets (`DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_CERT`,
`DATABASE_CLIENT_KEY`, `MONGO_URL`, and the app's `SETTINGS` values) as a single
JSON object fetched once at startup over HTTP/1.1 via `virtio-net`:

- **On QEMU (`unikernel.sh`, local dev on Linux/macOS, CI `test/hermit.sh`)**:
  the launcher starts an in-memory one-shot Unix-domain-socket HTTP server
  (`chmod 0600` socket inside a `chmod 0700` temp directory, **zero host TCP
  ports**), and forwards a private guest IP (`10.0.2.100:80`) to it via QEMU's
  user-mode `guestfwd=tcp:10.0.2.100:80-cmd:<bridge>`. QEMU receives only
  `env=PUNK_SECRETS_URL=http://10.0.2.100/secrets` — **no secrets and no
  bootstrap token** on `-append` or in `ps`. After serving the JSON payload
  once, the host server immediately unlinks the Unix socket, clears its buffer,
  and exits; any second request returns `410 Gone`.
- **On Firecracker ([ADR 0020](0020-microvm-deployment.md))**: the launcher /
  future `ambit-roc` adapter writes the same JSON object into Firecracker's
  in-memory **MMDS v2** over Firecracker's Unix API socket (`PUT /mmds`) and
  passes `env=PUNK_SECRETS_URL=http://169.254.169.254/latest/meta-data/punk-secrets`
  on `boot_args` — again **no secrets and no bootstrap token** on `boot_args` or
  in config files on disk. Because the URL targets `169.254.169.254`, the guest
  performs the standard two-step MMDS v2 session-token exchange
  (`PUT /latest/api/token` with `X-metadata-token-ttl-seconds: 60`, then `GET`
  with `X-metadata-token`). Once the guest completes startup (or becomes ready
  on its listening port), the Firecracker adapter clears MMDS (`PUT /mmds` with
  `{}`), matching QEMU's one-shot revocation rather than leaving secrets
  readable for the VM's entire lifetime. As defense in depth,
  `punk-server-http` also keeps link-local metadata addresses (`169.254.0.0/16`
  and IPv4-mapped/NAT64 equivalents) and `10.0.2.100` blocked even when
  `allow_private_ips(true)` is enabled.
- **On external secret stores (optional future/production path)**: the same
  `PUNK_SECRETS_URL` can point to an `https://` endpoint verified with `rustls`
  (using bundled roots or the build-time embedded CA from ADR 0019), e.g. a
  local agent on the Firecracker TAP gateway or a cloud secret manager.
- **Public trust roots stay in ADR 0019**: `ca.pem` / `DATABASE_CA` remain
  embedded at build time (they are public trust anchors, not secrets, and may be
  needed to verify TLS before fetching from an external `https://` store).

| Criterion | A. Build-time | B. Non-net device | B'. Firecracker MMDS | C. All via HTTP | D. Hybrid (proposed) |
| --- | --- | --- | --- | --- | --- |
| Hidden from `ps`, VM config, logs | Yes | Yes | Yes | Yes | Yes (0 secrets, 0 tokens on QEMU & Firecracker) |
| Unprivileged QEMU (Linux + macOS) | Yes | No (`fw_cfg`/vsock/fs) | No (FC only) | Yes | Yes (`guestfwd` + `0600` Unix socket) |
| Firecracker `v1.18` (ADR 0020) | Yes | No (Hermit MMIO) | Yes | Yes | Yes (MMDS v2 over `virtio-net`, cleared after startup) |
| Rotation without image rebuild | No | Yes | Yes | Yes | Yes |
| Supports #195 mTLS private keys (~2–4 KiB) | Yes (secret image) | Depends on device | Yes | Yes | Yes |
| No Hermit `0.13.2` / `ambit` changes | Yes | No | Yes | Yes | Yes |
| Keeps simple non-secret apps simple | Yes | No | No | No | Yes |

## Measured QEMU spike

To verify Option D before proposing it, we committed a reproducible Hermit
`0.13.2` spike harness in `test/hermit-secret-spike/` (`Cargo.toml`,
`Cargo.lock`, `main.rs`) and runner `test/hermit-secret-spike.py` (mirroring
`test/hermit-boot-probe/` from #204). It uses the exact `hermit` features of
`examples/tutorial/notes` (`acpi`, `pci`, `tcp`, `dhcpv4`, `dns`, `virtio-net`;
`HERMIT_LOG_LEVEL_FILTER=Warn`; `hermit-loader v0.5.6` with `LOADER_LOG=warn`)
and boots under unprivileged QEMU `8.2.2` (software TCG, no KVM, 1 vCPU,
256 MiB RAM) with a 2,006-byte JSON payload containing `DATABASE_URL`,
`DATABASE_OWNER_URL`, a fresh 2048-bit RSA private key PEM for
`DATABASE_CLIENT_KEY`, and `API_KEY`.

Reproduce with:

```sh
python3 test/hermit-secret-spike.py --runs 5 --check-chardev-hang
```

Two QEMU transport variants were measured:

1. **`-chardev socket` + `guestfwd=...-chardev:secrets`** (`--check-chardev-hang`):
   the guest receives the payload, but QEMU's `-chardev socket` does not
   translate host Unix-socket EOF into a SLIRP TCP `FIN`, causing Hermit's
   `sys_close()` on `drop(TcpStream)` to block indefinitely waiting for TCP
   teardown (`hung_on_tcp_close=True`). **Ruled out.**
2. **`guestfwd=tcp:10.0.2.100:80-cmd:<bridge>`** bridging stdin/stdout to a
   `0600` Unix socket inside a `0700` temp directory (zero host TCP ports),
   revoking the socket immediately on the first accepted connection and
   returning `HTTP/1.1 410 Gone` on any subsequent request:
   - **5/5 runs succeeded** (`exit status 0`, QEMU `isa-debug-exit` rc 3; also
     verified 20/20 consecutive runs with zero hangs).
   - **Guest fetch latency** (connect + write + streaming header/body read +
     EOF drain): median **103.17 ms**, max **133.46 ms**.
   - **Total QEMU/TCG wall time** (boot + DHCP + 2,006 B secret fetch + second
     `410 Gone` probe + shutdown): median **619.78 ms**, max **758.78 ms**.
   - **One-shot revocation**: second `GET /secrets` from inside the guest
     received `HTTP/1.1 410 Gone` (`0` bytes) and the host Unix socket was
     already unlinked.
   - **Leak check**: `/proc/<qemu_pid>/cmdline` contained only
     `-append env=PUNK_SECRETS_URL=http://10.0.2.100/secrets` — zero passwords,
     zero private-key bytes, zero API keys, and zero tokens. The VM serial log
     likewise contained zero secret values.
   - **Kernel teardown note discovered during the spike**: Hermit `0.13.2`'s
     `sys_close()` (`kernel/src/fd/socket/tcp.rs:77-111`) blocks until smoltcp
     leaves active TCP states. If the guest drops `TcpStream` immediately after
     reading `Content-Length` bytes without waiting for the peer's
     `Connection: close` `FIN`, it can race QEMU SLIRP teardown and hang
     `sys_close()` intermittently (~1 in 7–10 runs). Draining to peer EOF
     (`read() == 0`, rejecting any trailing bytes past `Content-Length`) before
     dropping `TcpStream` eliminates the race completely (20/20 clean runs).

## Relation to microVM deployment (#8 / ADR 0020)

[ADR 0020](0020-microvm-deployment.md) accepted **Hermit + Firecracker** as the
primary microVM deployment candidate (`Firecracker v1.18.0`,
`hermit-loader v0.5.8`, virtio-MMIO without PCI/ACPI), with the deployment
default left open pending the `libkrun + crun` baseline (#232) and the
one-binary OCI runtime proof (#233).

Option D aligns directly with ADR 0020:

- **Same guest binary for QEMU and Firecracker**: the guest only speaks HTTP/1.1
  over `virtio-net`, which already works on both QEMU PCI and Firecracker MMIO
  (no `virtio-vsock` MMIO kernel patch required).
- **MMDS v2 on Firecracker**: Firecracker's `--no-api --config-file` mode used
  in `test/firecracker-hermit.py` writes `boot_args` to disk; switching a real
  deployment (or the future `ambit-roc` microVM adapter in #233) to Firecracker's
  API socket lets the adapter push secrets directly into MMDS (`PUT /mmds`) in
  memory with zero secret bytes on disk or in `boot_args`, then clear MMDS
  (`PUT /mmds` with `{}`) as soon as the guest finishes startup. Hermit
  `0.13.2`'s DHCP client installs a default IPv4 route
  (`kernel/src/executor/network.rs:144`), sending `169.254.169.254` frames out
  `virtio-net` where Firecracker's MMDS intercepts them; the implementation
  follow-up must verify live MMDS v2 reachability and post-startup clearing
  under Firecracker `v1.18.0` on the KVM runner.
- **If `libkrun + crun` later becomes the deployment default**: `libkrun` runs
  the standard Linux static binary (which reads process env vars / files
  directly), and Hermit remains supported under QEMU and Firecracker via this
  channel without affecting Linux or container hosts.

## Proposed decision

Adopt **Option D**:

1. **Wire format and guest helper (`platforms/server/host` or `platforms/server/hermit`)**:
   - Add a small `hermit_secrets` loader module using only `std::net::TcpStream`
     and `punk-server`'s existing zero-dependency JSON parser
     (`punk_server::capabilities::Json`) — **zero new crate dependencies**, zero
     new `unsafe`, zero `ambit` API changes, and zero new Hermit kernel
     features.
   - **Bounded time**: enforce a **5-second total deadline** across connect,
     request write, header read, body read, and EOF drain, failing closed on
     timeout so a stuck bridge can never hang startup. Because Hermit `0.13.2`
     defines `SO_RCVTIMEO`/`SO_SNDTIMEO` (`kernel/src/syscalls/socket/mod.rs:79-80`)
     without implementing them in `setsockopt` and ignores `O_NONBLOCK` inside
     `tcp::Socket::connect` (`kernel/src/fd/socket/tcp.rs:284-305`), the loader
     bounds `connect` via a helper-thread `mpsc::sync_channel` `recv_timeout`
     (startup fails closed and exits the VM if it expires) and bounds write,
     read, and EOF drain via `set_nonblocking(true)` (`kernel/src/fd/socket/tcp.rs:469`)
     plus a monotonic `Instant` deadline (verified in
     `test/hermit-secret-spike/main.rs`).
   - **Streaming size caps**: cap HTTP response headers at **16 KiB** while
     reading, require `Content-Length <= 65536` (**64 KiB**) before allocating
     body storage, stop immediately if the stream exceeds `Content-Length` or
     64 KiB, and drain to peer EOF (`read() == 0`, rejecting any trailing bytes)
     before dropping `TcpStream`.
   - **Payload validation and duplicate keys**: the channel returns a flat JSON
     object mapping env-var names to UTF-8 strings (`{"DATABASE_URL": "...", ...}`).
     Non-object JSON, non-string values, or non-200 HTTP responses fail closed
     at startup. Because `punk_server::capabilities::Json::parse` stores fields
     in `Json::Object(Vec<(String, Json)>)` without deduplicating or rejecting
     duplicate keys (`platforms/server/host/src/capabilities.rs:17`),
     `hermit_secrets` itself checks for duplicate keys while building its map
     (`BTreeMap::insert(...).is_some()` -> startup error naming only the error
     class and key name, never any value or raw response bytes).
   - **Strict plaintext URL allowlist**: plain `http://` is restricted strictly
     to the two VMM-internal, zero-host-port addresses `10.0.2.100` (QEMU
     `guestfwd`) and `169.254.169.254` (Firecracker MMDS, which uses the
     two-step MMDS v2 `PUT /latest/api/token` + `X-metadata-token` flow). Any
     other host (including a custom host-side secret agent or cloud secret
     store) must use `https://` verified with `rustls` (bundled roots or the
     ADR 0019 embedded CA).
2. **Fail-closed startup in `hermit.rs`**:
   - On Hermit, `hermit.rs` **refuses** secrets passed on the kernel command
     line (`DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_KEY`,
     `MONGO_URL`, or any `SETTINGS` key found in `std::env` when the app
     declares `SETTINGS` or database capabilities) with a clear error pointing
     to `PUNK_SECRETS_URL` / `unikernel.sh`.
   - When `PUNK_SECRETS_URL` is set, `hermit.rs` fetches the JSON object once at
     startup, extracts the host-wired database credentials (`DATABASE_URL`,
     `DATABASE_OWNER_URL`, `DATABASE_CLIENT_CERT`, `DATABASE_CLIENT_KEY`,
     `MONGO_URL`), populates `punk_server::Settings` via `Settings::set` for the
     names listed in `@crate@::SETTINGS`, and passes that `Settings` to
     `@crate@::init` — **`.punk` app code is unchanged**.
   - Every error message (missing `PUNK_SECRETS_URL`, timeout, HTTP error,
     oversized response, invalid JSON, duplicate key, missing key) omits all
     secret values and raw response bodies.
   - Apps with **no** database capability and an empty `SETTINGS` (`http`-only
     scaffold) do not require `PUNK_SECRETS_URL`.
3. **Firecracker MMDS lifetime and outbound HTTP SSRF defense**:
   - The Firecracker launcher / future `ambit-roc` adapter clears MMDS
     (`PUT /mmds` with `{}` over Firecracker's Unix API socket) as soon as the
     guest completes startup / becomes ready, closing the post-startup read
     window.
   - `punk-server-http` (`platforms/server/http/src/lib.rs`) must keep
     link-local metadata addresses (`169.254.0.0/16`, IPv4-mapped
     `::ffff:169.254.0.0/112`, NAT64 `64:ff9b::169.254.0.0/112`) and the QEMU
     secret-channel IP (`10.0.2.100`) blocked **even when
     `allow_private_ips(true)` is enabled**, so an app permitted to call
     private/internal services can never SSRF Firecracker MMDS or the QEMU
     bridge. This interaction is also documented in `docs/security.md`.
4. **QEMU launchers and `libexec/punk-secrets` helper**:
   - Ship a small Zig helper executable `libexec/punk-secrets` alongside
     `libexec/punk-fmt`, `libexec/punk-review`, `libexec/punk-project`,
     `libexec/punk-docs`, and `libexec/punk-pkg` (built in `build.zig` and
     bundled in `tools/release/package.sh`). It provides both halves of the QEMU
     channel — serving the in-memory JSON bundle once over a `0600` Unix domain
     socket in a `0700` temp directory (unlinking the socket on the first
     accepted connection) and acting as the `guestfwd=tcp:10.0.2.100:80-cmd:`
     stdin/stdout bridge (returning `410 Gone` after revocation). Because macOS
     12.3+ no longer ships Python 3 preinstalled (only the Xcode CLT stub),
     bundling `libexec/punk-secrets` with `punk` gives Linux and macOS users
     zero extra runtime dependencies; Python 3 remains only in the reproducible
     dev spike script (`test/hermit-secret-spike.py`) or as an optional fallback
     if `unikernel.sh` runs without `punk` installed.
   - `tools/new/server/unikernel.sh` and the example launchers collect
     `DATABASE_URL`, `DATABASE_OWNER_URL`, `DATABASE_CLIENT_CERT`,
     `DATABASE_CLIENT_KEY`, `MONGO_URL`, and the `SETTINGS` vars from the host
     environment, pass them to `punk-secrets` over a pipe (never in argv), and
     pass only non-secret config (`PORT`, `MONGO_DATABASE`, `BASE_URL`,
     `PUNK_SECRETS_URL=http://10.0.2.100/secrets`) on QEMU `-append`.
   - User invocation stays unchanged:
     `DATABASE_URL=... API_KEY=... sh .punk/host/unikernel.sh`.
5. **Migration and no `-append` escape hatch**:
   - Refusing secrets on `-append` is a **breaking change** for anyone launching
     Hermit images directly without `unikernel.sh` (custom QEMU/Firecracker
     scripts, CI fixtures, and existing example launchers). The follow-up PR
     updates `tools/new/server/unikernel.sh`, `test/hermit.sh`,
     `test/hermit-mongo.sh`, the example launchers (`examples/tutorial/notes`,
     `examples/tutorial/notes-users`, `examples/shortener-mongo`),
     `docs/tutorial/src/unikernel.md`, and the release notes together.
   - There is deliberately **no `-append` secret escape hatch** (not even a
     dev-only flag): an escape hatch that exists can be left enabled in
     production, whereas local development already works transparently through
     `sh .punk/host/unikernel.sh`.
6. **Unblocking Postgres mTLS on Hermit (#195)**:
   - Once this channel lands, `hermit.rs` reads `DATABASE_CLIENT_CERT` and
     `DATABASE_CLIENT_KEY` from the fetched secret bundle (or embedded cert +
     fetched key) and passes them to `punk-server-postgres`, removing the
     startup refusal added in PR #201.

## Consequences

- **No secrets on `-append` or in `ps`**: QEMU and Firecracker command lines and
  config files hold no passwords, API keys, signing keys, or mTLS private keys.
- **No `-append` size bottleneck**: 2–4 KiB PEM private keys and large `SETTINGS`
  sets work without touching `hermit-loader`'s 4 KiB allocator.
- **Rotation without rebuild**: restarting the VM with updated host secrets or
  MMDS data rotates credentials using the same compiled unikernel ELF.
- **Zero extra host runtime dependencies on QEMU**: shipping
  `libexec/punk-secrets` alongside the other `punk` libexec binaries keeps
  `unikernel.sh` self-contained on both Linux and macOS (where Python 3 is not
  preinstalled since macOS 12.3).
- **Custom launcher migration**: custom scripts that pass secrets on `-append`
  must switch to `PUNK_SECRETS_URL` (via `punk-secrets` on QEMU or MMDS v2 on
  Firecracker); there is no `-append` fallback.
- **Remaining host trust**: the host user running the VMM still holds the
  secrets in memory (just as the OS user on Linux can read `/proc/<pid>/environ`).
  The win is removing secrets from world-readable process lists (`ps`), VM
  configs on disk, boot logs, and the compiled unikernel image.

## Follow-up implementation

Once Eelco accepts this ADR, implementation proceeds in a dedicated follow-up
issue covering:

1. The `hermit_secrets` HTTP/1.1 + MMDS v2 + JSON loader module with unit tests
   for:
   - bounded 5 s connect/write/read/EOF-drain deadline;
   - streaming 16 KiB header and 64 KiB body caps (`Content-Length` rejection
     before allocation, overrun abort, and trailing-byte rejection);
   - duplicate JSON keys rejected by the loader (`Json::Object` preserves all
     pairs), non-object JSON, non-string values, and malformed JSON;
   - non-200 HTTP status, missing required keys, strict plaintext allowlist
     (`10.0.2.100` and `169.254.169.254` only), and verifying secret values
     never appear in error strings.
2. Keeping `169.254.0.0/16` (including `169.254.169.254` and IPv4-mapped /
   NAT64 equivalents) and `10.0.2.100` blocked in `punk-server-http` even when
   `allow_private_ips(true)` is enabled, with unit tests.
3. Implementing `libexec/punk-secrets` (built in `build.zig`, packaged in
   `tools/release/package.sh`) and wiring `tools/new/server/server/src/hermit.rs`,
   `tools/new/server/http/src/hermit.rs`, `tools/new/server/unikernel.sh`, and
   the example Hermit hosts (`examples/tutorial/notes`,
   `examples/tutorial/notes-users`, `examples/shortener-mongo`) to use
   `PUNK_SECRETS_URL` and fail closed if secrets are passed on `-append`.
4. Regression tests in `test/hermit.sh` and `test/hermit-mongo.sh` asserting
   that **no secret appears in QEMU's command-line arguments
   (`/proc/<pid>/cmdline`) or in the VM serial log**, that missing/revoked
   secrets or `-append` secrets fail closed at startup without printing values,
   and that one-shot delivery returns `410 Gone` on a second fetch.
5. Enabling Postgres mTLS (`DATABASE_CLIENT_CERT` / `DATABASE_CLIENT_KEY`) on
   Hermit (#195) over the new channel, plus verifying live Firecracker MMDS v2
   reachability and post-startup `PUT /mmds {}` clearing on the KVM runner
   alongside ADR 0020's follow-ups.
6. Updating `docs/security.md`, `docs/tutorial/src/unikernel.md`, and release
   notes (calling out the breaking change for custom launchers) once the
   implementation lands.
