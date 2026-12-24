# As a unikernel

A container still has an operating system under it: a Linux kernel with
hundreds of system calls, file systems, users and processes, of which the
server uses a handful. A **unikernel** leaves all of that out. The app, its
server and a small kernel ([Hermit](https://hermit-os.org)) are linked into
one image of a few MB, which boots as a virtual machine and does nothing else.
There is no shell, no other program and no file in it: the only way in is the
port.

The notes API runs that way without changes to `src/Main.punk`: only the
wiring in Rust is different.

## What you need

punk-lang v0.1.3 or later (`punk version`; to update, run the installer of
[Install punk](install.md) again), and QEMU, which runs the virtual machine:

```sh
brew install qemu
```

Hermit runs on x86-64, so on a Mac with Apple silicon QEMU emulates an Intel
processor. That's slower than a real one, but plenty for trying it out.

The rest comes by itself: the first time, the script below adds Rust's
standard library for Hermit to the Rust the server uses (from
[hermit-os/rust-std-hermit](https://github.com/hermit-os/rust-std-hermit)).

Earlier scaffolds placed the host in `server/`. If your project has
`server/unikernel.sh`, run that script from the project root.
For notes projects that predate Hermit support, create a fresh scaffold
with `--db postgres` and the same app name. Copy over the app's sources,
manifest and settings.

## Boot it

Postgres is still running on your Mac from the chapters before. In the
folder of the server:

```sh
sh .punk/host/unikernel.sh
```

(with `API_KEY` still set from [Settings and a secret](settings.md):
`unikernel.sh` passes the settings named in `SETTINGS` in `.punk/host/src/lib.rs`
through the startup secret channel).
The first build takes a few minutes: it also compiles the kernel. Then QEMU
starts, the loader and the kernel say a few things, and then the app:

```text
INFO notes::hermit: applied version 1 of schema.sql
INFO notes::hermit: applied version 2 of schema.sql
INFO notes::hermit: notes listens on http://0.0.0.0:8080
```

(or nothing about `schema.sql`, if the database already has both versions).
From another terminal, the same API as before:

```sh
curl -s localhost:8080/notes -H "Authorization: Bearer $API_KEY" \
    -d '{"title": "Unikernel", "body": "it boots"}'
curl -s localhost:8080/notes
```

The notes you made with `punk run` are there too: it is the same database.
Stop the virtual machine with Ctrl-C.

The image itself is `target/x86_64-unknown-hermit/release/notes`, about 4 MB.

## How it reaches the database

The virtual machine has a network of its own, which QEMU connects to your
Mac: inside it, your Mac is `10.0.2.2`. So without settings `unikernel.sh`
gives the app these URLs:

```sh
DATABASE_URL=postgres://notes_app@10.0.2.2/notes?sslmode=disable
DATABASE_OWNER_URL=postgres://<you>@10.0.2.2/notes?sslmode=disable
```

To Postgres the connections come from your Mac itself, so it lets them in
as it does for `punk run`. `sslmode=disable` is needed here: `10.0.2.2` is
not `localhost` to the server, so without it the server would ask for TLS
(see [In a container](container.md#tls)), and the traffic never leaves your
Mac anyway.

A unikernel has no environment variables of its own, so `unikernel.sh`
delivers secrets (`DATABASE_URL`, `DATABASE_OWNER_URL`, `MONGO_URL`, and the
app's `SETTINGS`) once at startup over HTTP from `libexec/punk-secrets`
(`PUNK_SECRETS_URL=http://10.0.2.100/secrets`, forwarded over QEMU user-mode
networking to a `0600` Unix domain socket and revoked immediately after the first
fetch, with `410 Gone` on any retry). Nothing secret appears in `ps` or QEMU's
command line, values may include spaces or newlines, and `src/hermit.rs` turns
them into `Settings` so `.punk` app code stays unchanged. Non-secret settings
(`PORT`, optional `DATABASE_CA`) still go on `-append`. Set `DATABASE_URL` and
`DATABASE_OWNER_URL` yourself for another database:

```sh
DATABASE_OWNER_URL='postgres://notes_owner:...@db.example.com/notes' \
DATABASE_URL='postgres://notes_app:...@db.example.com/notes' \
    sh .punk/host/unikernel.sh
```

**Custom launchers (breaking change).** Hermit images refuse secrets passed on
the kernel command line (`-append env=DATABASE_URL=...`, `DATABASE_OWNER_URL`,
`DATABASE_CLIENT_KEY`, `MONGO_URL`, or any `SETTINGS` key), with no fallback.
Boot through `.punk/host/unikernel.sh`, or deliver the JSON secret bundle at
startup via `PUNK_SECRETS_URL` (`http://10.0.2.100/...` via `punk-secrets` on
QEMU, or `http://169.254.169.254/...` via MMDS v2 on Firecracker).

By default `unikernel.sh` builds both the Hermit kernel (`HERMIT_LOG_LEVEL_FILTER=Warn`)
and `hermit-loader` (`LOADER_LOG=warn`) at `Warn`. To turn verbose kernel and
loader boot logs back on while debugging, run:

```sh
HERMIT_LOG_LEVEL_FILTER=Info sh .punk/host/unikernel.sh
```

TLS and DNS work as in the container, with one difference: a unikernel has no
files, so `sslrootcert=<file>` can't be used. By default the server verifies
the database's certificate against Mozilla's bundled root authorities. For a
database with a private or cloud-specific certificate authority, put the PEM
file as `ca.pem` next to `punk.toml`, or pass it base64-encoded in
`DATABASE_CA` when building the image:

```sh
DATABASE_CA="$(base64 < ca.pem | tr -d '\n')" \
DATABASE_OWNER_URL='postgres://notes_owner:...@db.example.com/notes?sslmode=verify-full' \
DATABASE_URL='postgres://notes_app:...@db.example.com/notes?sslmode=verify-full' \
    sh .punk/host/unikernel.sh
```

`build.rs` embeds the CA into the unikernel image (rather than passing it on
QEMU's `-append` line, whose loader allocator caps the command line below
typical CA sizes; see [ADR 0019](https://github.com/eelcoh/punk/blob/main/docs/adr/0019-hermit-database-ca.md)).
On Linux, `DATABASE_CA` is read from the environment at runtime. In both cases
a custom CA replaces the bundled root authorities (it does not add to them),
and setting both `sslrootcert` and `DATABASE_CA` (or both `DATABASE_CA` and
`ca.pem`) is an error.

For a database that asks for a client certificate, set `DATABASE_CLIENT_CERT`
and `DATABASE_CLIENT_KEY` to the base64-encoded PEM, as on Linux. They are
the same for the app and the owner connection. `sslcert` and `sslkey` name
files, so they don't work in a unikernel. `unikernel.sh` passes both values
through the secret channel, like the database URLs; the key never reaches the
kernel command line:

```sh
DATABASE_CLIENT_CERT="$(base64 < client.pem | tr -d '\n')" \
DATABASE_CLIENT_KEY="$(base64 < client.key | tr -d '\n')" \
DATABASE_OWNER_URL='postgres://notes_owner:...@db.example.com/notes?sslmode=verify-full' \
DATABASE_URL='postgres://notes_app:...@db.example.com/notes?sslmode=verify-full' \
    sh .punk/host/unikernel.sh
```

## What is different from the container

`src/main.rs` (on your Mac and in the container) and `src/hermit.rs` (in
the unikernel) give the app the same capabilities: the database, the clock,
random numbers and the log. What differs is around it:

- **No lockdown.** On Linux, `main.rs` locks the process to its ports with
  Landlock and seccomp. A unikernel has nothing to lock: no other files, no
  other programs, no other users.
- **One app per machine.** The image boots as a whole virtual machine. QEMU
  is for trying it out and for tests. The deployment target is a Firecracker
  microVM, which needs a Linux host with KVM.
- **Tests stay the same.** `punk test` runs on your Mac; the
  unikernel is only another way to run the same server.

Under the hood the Postgres driver needs a few small changes to run on
Hermit; punk keeps those in
[`platforms/server/hermit`](https://github.com/eelcoh/punk/tree/main/platforms/server/hermit),
and `.punk/host/Cargo.toml` uses them (`[patch.crates-io]`). Elsewhere they are
the same as on crates.io.

Next: [users with tokens](users.md).

## A MongoDB example

The repository's Mongo shortener runs in the same QEMU setup. From a
checkout with a built compiler, run
`sh examples/shortener-mongo/.punk/host/unikernel.sh` with `MONGO_URL`
pointing to a reachable MongoDB replica set. The host is available to
the guest at `10.0.2.2`. Use a `mongodb://` URI with explicit replica-set
addresses and TLS for a deployment. Hermit does not support
`mongodb+srv://`.

The shortener creates and redirects links over HTTP. Removing a link
uses a MongoDB transaction, so it requires a replica set even for a
single-node test.
