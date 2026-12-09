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

(with `API_KEY` still set from [Settings and a secret](settings.md): the
script gives the app the settings named in `SETTINGS` in `.punk/host/src/lib.rs`).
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
passes them on the kernel's command line (`env=DATABASE_URL=...`, and
`env=API_KEY=...` for the app's own settings), and `src/hermit.rs` reads them
with `std::env::var`, as `main.rs` does. A value there can't contain a space. Set
`DATABASE_URL` and `DATABASE_OWNER_URL` yourself for another database:

```sh
DATABASE_OWNER_URL='postgres://notes_owner:...@db.example.com/notes' \
DATABASE_URL='postgres://notes_app:...@db.example.com/notes' \
    sh .punk/host/unikernel.sh
```

By default `unikernel.sh` builds both the Hermit kernel (`HERMIT_LOG_LEVEL_FILTER=Warn`)
and `hermit-loader` (`LOADER_LOG=warn`) at `Warn` so the kernel command line
(which includes database passwords and `Secret` values) is not printed to the
serial console. To turn verbose kernel and loader boot logs back on while
debugging, run:

```sh
HERMIT_LOG_LEVEL_FILTER=Info sh .punk/host/unikernel.sh
```

Note that `Info` (or `Debug`/`Trace`) prints the `-append` arguments on the
serial console, so only use it during local debugging without production
credentials. Even at `Warn`, the kernel command line is still visible to
whoever controls the VM host (QEMU/Firecracker configuration and the host's
process list, e.g. `ps`), so treat the VM host as trusted (passing secrets off
the kernel command line is tracked in
[#194](https://github.com/eelcoh/punk/issues/194)).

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

## What is different from the container

`src/main.rs` (on your Mac and in the container) and `src/hermit.rs` (in
the unikernel) give the app the same capabilities: the database, the clock,
random numbers and the log. What differs is around it:

- **No lockdown.** On Linux, `main.rs` locks the process to its ports with
  Landlock and seccomp. A unikernel has nothing to lock: no other files, no
  other programs, no other users.
- **One app per machine.** The image boots as a whole virtual machine, so it
  runs where virtual machines run, not where containers run.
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
