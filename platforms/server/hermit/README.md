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

## What doesn't work yet on Hermit

- `sslrootcert=<file>`: a unikernel has no files, so embed custom CA PEM
  certificate(s) into the image at build time via `ca.pem` next to `punk.toml`
  or `DATABASE_CA` (base64-encoded PEM), which replaces the bundled
  `webpki-roots` ([ADR 0019](../../../docs/adr/0019-hermit-database-ca.md)).
  Without a custom CA, TLS verifies against Mozilla's bundled roots
  (`webpki-roots`), and host names are resolved through Hermit's DNS (`dns`
  kernel feature, covered with TLS verification in `test/hermit.sh`).
- Postgres client certificates (mTLS): tracked in
  [#162](https://github.com/eelcoh/punk/issues/162).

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
