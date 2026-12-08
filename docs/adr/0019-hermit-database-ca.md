# ADR 0019: Custom Postgres CA Certificates on Hermit

- **Status**: Accepted (2026-12-08)
- **Context**: [#186](https://github.com/eelcoh/punk/issues/186), [#162](https://github.com/eelcoh/punk/issues/162), PR [#187](https://github.com/eelcoh/punk/pull/187)

## Context

`punk-server-postgres` requires TLS by default for any non-loopback database
and always verifies the server certificate and hostname. By default it trusts
Mozilla's bundled root authorities (`webpki-roots`). On Linux and macOS, a
deployment that connects to a Postgres instance signed by a private or
cloud-specific CA can pass `sslrootcert=<file.pem>` in `DATABASE_URL` /
`DATABASE_OWNER_URL` (replacing the bundled roots), or set `DATABASE_CA`
(base64-encoded PEM, also replacing the bundled roots).

A Hermit unikernel has no filesystem, so `sslrootcert=<file.pem>` cannot be
used. Issue #186 initially proposed passing `DATABASE_CA` as a base64-encoded
PEM certificate on the QEMU Multiboot command line (`-append
"env=DATABASE_CA=..."`), the same way `unikernel.sh` passes `DATABASE_URL`,
`DATABASE_OWNER_URL`, and app settings.

Testing that approach in CI (PR #187) hit a hard limit in `hermit-os/loader`:

```text
[LOADER] Loading kernel to 0x800000..0xb9efa8
[LOADER] panicked at library/alloc/src/alloc.rs:438:13:
memory allocation of 1454 bytes failed
```

In `hermit-os/loader` `v0.5.6` (the loader compatible with Hermit kernel
`0.13.2`, and unchanged in `v0.5.8` / `main`), the x86-64 Multiboot loader's
entire global allocator is a **4 KiB static bump allocator**
(`src/os/none/allocator/bootstrap.rs`, `const SIZE: usize = 4 * 1024;`) that
never frees. During boot, `DeviceTree::create()`
(`src/arch/x86_64/multiboot.rs`) clones `multiboot.command_line()` into a
`String`, copies it into `vm_fdt::FdtWriter` (growing a `Vec` on the bump
allocator), and allocates the finished FDT buffer. That consumes roughly 4x
the command-line length out of 4,096 bytes, capping the entire QEMU `-append`
string at roughly **800 bytes**.

Base64-encoding a PEM certificate double-encodes the DER bytes:

- A single ECDSA P-256 CA is ~740–840 bytes as `base64(PEM)` (~492 B as
  `base64(DER)`).
- A single RSA-2048 cloud CA (AWS RDS, Google Cloud SQL, etc.) is ~1,500–2,700
  bytes as `base64(PEM)` (~1,100–1,900 B as `base64(DER)`), and multi-cert
  chains with intermediates are several KiB.

Even raw `base64(DER)` cannot carry a real RSA-2048 cloud CA through
`hermit-loader`'s 4 KiB Multiboot command-line budget. In addition, Hermit's
kernel logs `info!("bootargs = {args}")` on startup, which would echo anything
placed on `-append` to the serial console.

## Options considered

### A. Build the CA into the Hermit image (chosen)

Read the custom CA at build time in `build.rs` when targeting
`x86_64-unknown-hermit`, from either `DATABASE_CA` (base64-encoded PEM,
matching the Linux env var) or a `ca.pem` file next to `punk.toml` (plain
PEM). Setting both is a build error. `build.rs` writes plain PEM bytes to
`$OUT_DIR/database-ca.pem` (empty when neither is given), and `hermit.rs`
embeds it with `include_bytes!` and passes it to `Postgres::new_with_ca_pem` /
`Owner::connect_with_ca_pem`.

- *Pros*:
  - Works with arbitrary CA sizes (RSA-2048, RSA-4096, multi-certificate
    chains) under QEMU, Firecracker, and `uhyve` without touching
    `hermit-loader`.
  - Fits the unikernel deployment model: a unikernel image is already built per
    deployment with `schema.sql` and `capabilities.json` baked in, and a CA
    certificate is public trust configuration, not a secret.
  - Keeps `-append` short and keeps certificate material out of Hermit's
    `bootargs` boot log.
  - Keeps the same `DATABASE_CA="$(base64 < ca.pem | tr -d '\n')" sh
    .punk/host/unikernel.sh` invocation working for users, while also allowing
    a plain `ca.pem` file without base64 encoding.
  - Linux hosts keep runtime `DATABASE_CA` (base64 PEM) and `sslrootcert`, and
    Hermit images built without an embedded CA still accept runtime
    `DATABASE_CA` when booted under hypervisors without the 4 KiB loader cap
    (such as `uhyve`).
- *Cons*:
  - Rotating a custom CA on a QEMU/Firecracker unikernel requires rebuilding
    the image rather than only changing `-append`.

### B. Pass the CA through QEMU `fw_cfg` or a second Multiboot module

- *Pros*: Purely runtime delivery without rebuilding the image.
- *Cons*: Neither mechanism is supported by `hermit-loader v0.5.6` / Hermit
  `0.13.2`. `find_kernel()` in `hermit-loader` loads only the first Multiboot
  module and does not expose extra modules in `BootInfo`, and `hermit-rs` has
  no QEMU `fw_cfg` driver.

### C. Patch or wait for a newer `hermit-loader` with a larger heap

- *Pros*: Keeps runtime `-append` delivery on QEMU.
- *Cons*: Only raises the command-line limit rather than removing it; still
  echoes the CA in Hermit's `bootargs` kernel log; requires hosting and
  maintaining a custom loader binary because `hermit-os/loader v0.5.7+` is not
  compatible with Hermit kernel `0.13.2` and `v0.5.8` still has the 4 KiB
  allocator.

## Decision

Adopt **Option A**:

1. `punk-server-postgres` supports custom trust roots via both base64-encoded
   PEM (`Postgres::new_with_ca` / `Owner::connect_with_ca`) and plain PEM bytes
   (`Postgres::new_with_ca_pem` / `Owner::connect_with_ca_pem`). Both replace
   the bundled `webpki-roots` rather than adding to them, reject being combined
   with `sslrootcert` in the connection URL, and never log certificate
   contents.
2. On Linux and macOS (`main.rs`), `DATABASE_CA` is read from the process
   environment at startup (base64-encoded PEM), alongside `sslrootcert=<file>`.
3. On Hermit (`x86_64-unknown-hermit`), `build.rs` embeds an optional custom CA
   into `$OUT_DIR/database-ca.pem` from either `DATABASE_CA` (base64-encoded
   PEM) or `ca.pem` next to `punk.toml` (plain PEM); setting both is a build
   error. `unikernel.sh` does not pass `DATABASE_CA` on QEMU `-append`.
4. `hermit.rs` includes `$OUT_DIR/database-ca.pem` with `include_bytes!`. When
   non-empty it passes those plain PEM bytes to `Postgres::new_with_ca_pem` /
   `Owner::connect_with_ca_pem`. When empty, it falls back to runtime
   `std::env::var("DATABASE_CA")` (for hypervisors such as `uhyve` that have no
   4 KiB loader cap) or to the bundled `webpki-roots`. Setting both an embedded
   CA and a runtime `DATABASE_CA` is a startup error.

## Consequences

- `test/hermit.sh` exercises Hermit DNS resolution and TLS verification with a
  throwaway RSA-2048 CA embedded at build time, covering positive
  (`sslmode=verify-full`), untrusted CA (no embedded CA, bundled roots reject),
  and wrong-hostname (`other.test` rejected) cases with no external network
  dependency.
- Unikernel deployments using a custom Postgres CA rebuild the image when
  rotating that CA, matching how `schema.sql` and `capabilities.json` are
  updated.
- No custom `hermit-loader` fork or extra Hermit kernel features (such as
  `virtio-fs`) are needed.
