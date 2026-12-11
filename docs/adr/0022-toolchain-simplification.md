# ADR 0022: A Simpler Toolchain While Keeping Roc

- **Status**: Accepted (2026-12-11): B now; the prebuilt-host spike (C) on Linux and macOS first, Hermit as second step
- **Context**: Tooling (roadmap G), [ADR 0015](0015-project-layout-and-commands.md) (project layout and commands), [ADR 0021](0021-keep-roc-as-backend.md) (Roc stays the backend)
- **Related**: [ADR 0023](0023-ambit-roc-platforms.md) (where prebuilt hosts are built), [ADR 0020 draft, #204](https://github.com/eelcoh/punk/pull/204) (microVM deployment)

## Context

Three toolchains appear in punk-lang today: Zig (Roc's compiler and punk's
translator are Zig), the Roc compiler itself, and Rust/cargo (the platform
hosts). With Roc kept as the backend (ADR 0021), Zig and Roc can't go away.
The goal is that **a developer sees only the toolchain their role needs**.

What each role needs today (measured on `main`, `4b6f737`):

| Role | Needs | Why |
| --- | --- | --- |
| App developer, `cli` app | `punk` only | The release ships `bin/punk` (a shell wrapper), the compiler in `libexec/punk` (Roc's compiler with punk's translator) and a **prebuilt** `libhost.a` per target in `platforms/cli/targets/`. Roc links app and host itself. |
| App developer, `server` / `tui` app | `punk` + Rust (rustup, toolchain pinned by `rust-toolchain.toml`) | `punk run/build/test` drive `cargo` in `.punk/host/`. Its `build.rs` calls `punk build --target=... --output=libapp.a`; cargo then compiles the host crates from git (`eelcoh/punk` platforms, `eelcoh/ambit` at a pinned rev) and links. |
| App developer, unikernel | the above + Hermit's standard library (downloaded and verified by `unikernel.sh`) + QEMU | The Hermit image is linked by cargo for `x86_64-unknown-hermit`. |
| punk contributor | Zig 0.17.1 (exact) + Rust + Postgres/Mongo for the database tests | The compiler is built from source; the platform tests build every host. |

So app developers already need no Zig. The friction is (1) Rust for every
server and TUI app, including the first `punk new server`, (2) network access
to GitHub during the first app build (cargo fetches ambit and the platforms by
git), (3) long first builds (the whole host dependency tree compiles per app),
and (4) documentation that still mentions Zig in places app developers read.

The `cli` platform shows the target state: Roc's platform header lists
prebuilt inputs per target (`targets: { x64musl: { inputs: ["rcrt1.o",
"libhost.a", app, ...] } }`), and `punk build` produces the executable without
cargo.

## Options considered

### A. Status quo, better documentation

- *Pros*: no work beyond docs.
- *Cons*: Rust remains a requirement for most apps; first builds stay slow and
  need GitHub.

### B. `punk` installs and drives Rust for you

`punk doctor` checks and `punk setup` installs the pinned Rust toolchain
(via rustup) and the Hermit standard library; the release archive vendors the
host crates so cargo builds offline (`cargo --offline` with a vendored
source directory under `share/punk/vendor/`).

- *Pros*: cheap; removes the GitHub fetch and the "install Rust first" step
  from the tutorial; keeps per-app hosts and their minimal footprint.
- *Cons*: Rust is still installed and still compiles the host per app.

### C. Prebuilt hosts for `server` and `tui`, like `cli`

Release CI builds each platform host as a static library per target, and
`punk build` links app + host with Roc's linker. No cargo for app developers.

The hard part is that today's server host is wired **per app**: which
database drivers are compiled in, the embedded `schema.sql` and
`capabilities.json`, the CA bundle for Hermit, and the settings decoder.
Ways to handle that:

- A **small fixed matrix of variants** instead of one host per app:
  `server-http`, `server-postgres`, `server-mongo`, `server-postgres-mongo`,
  and one `tui` host, per target (Linux x64/arm64 musl, macOS x64/arm64,
  Hermit x64). Capabilities the app does not declare stay off at runtime
  (deny by default, as `punk.toml` already requires), and the variant keeps
  unused drivers out of the binary.
- **Per-app data goes in as data**, not as compiled Rust: `punk build` emits a
  small object with `schema.sql`, `capabilities.json` and the CA bundle as
  constant symbols that the host reads at startup.
- **Hermit**: the unikernel needs the Hermit kernel linked in. Roc's own
  linker does not produce Hermit images; linking `libhermit.a` + host + app
  for `x86_64-unknown-hermit` needs an ELF linker (in practice `rust-lld`).
  Shipping that linker is a small part of option D, so it is a second step
  with its own measurement (size added to the release, provenance), not part
  of the first spike. QEMU stays a runtime requirement.

**Trade-off with the capability-derived footprint.** Today a server binary
contains only what the app uses: no Postgres driver without Postgres, no
outbound HTTP client without `[capabilities.http]`. With fixed variants,
everything in a variant ships even when it is off at runtime. Staying
minimal for HTTP × Postgres × Mongo already means 8 variants per target.
The spike must show how much a coarser matrix costs in shipped code, and
the matrix may grow (or keep per-app builds for some combinations) if the
cost is too high.

- *Pros*: `punk` is the only toolchain for every app kind; first builds take
  seconds; the release controls exactly which host binaries run (built once
  in CI from pinned sources, with an `attack-surface.md` per variant).
- *Cons*: real work (linker inputs per target, the data object, Hermit
  linking); the release archive grows by roughly 20 static libraries; apps that
  want custom host code need an escape hatch.

### D. Bundle Zig or Rust inside `punk`

- *Cons*: hundreds of MB per release and a second compiler to keep secure.
  Rejected.

## Decision

Do **B now and C as a spike**, then make C the default if the spike passes.

1. **Roles and documentation.** The README, tutorial and `punk --help` state
   per role what is needed: app developers never need Zig; contributors need
   Zig 0.17.1 and Rust. Contributors who only change a platform host can use a
   released compiler through the `PUNK` environment variable that the host
   `build.rs` already reads, so they need no Zig either.
2. **`punk doctor` and offline host builds (B).** `punk doctor` reports
   missing or mismatched tools (Rust toolchain, Hermit std, QEMU, Docker) with
   the command to fix each; `punk setup` runs those commands after showing
   them. The release vendors the host crates and their dependencies, and the
   generated `.punk/host/` builds with `--offline`. The vendored set is
   exactly the CI-tested `Cargo.lock`, verified by checksum like the Hermit
   downloads in [#202](https://github.com/eelcoh/punk/pull/202). The release
   notes state the added size (measured in the first PR). No new network
   access at build time.
3. **Prebuilt-host spike (C), Linux and macOS first.** On the server
   platform, with the variant matrix and the data object above. Hermit is a
   second step once the linker question is answered. It passes when, on a
   clean Linux and a clean macOS machine without Rust:
   - `punk new server --db postgres x && cd x && punk test && punk build`
     works and the binary passes the existing container smoke test;
   - binary size **and** the attack-surface report (number of crates and
     lines shipped) per variant are each no worse than today's per-app build
     of the same app by more than an agreed margin (proposed: 10%).
   - Second step: the same app builds as a Hermit image without cargo and
     passes `test/hermit.sh`, with the linker and its release cost named.
4. **If the spike passes,** prebuilt hosts become the default for `server`
   and `tui`. The cargo path stays as `punk eject host`: it writes today's
   `.punk/host/` for apps that need custom Rust, and `punk run/build/test`
   keep using it when it exists.
5. **Where hosts are built.** The prebuilt hosts are produced by the Roc
   platform layer described in ADR 0023 and consumed by the punk release.

## Consequences

- The release workflow builds and checksums the host matrix; the release
  archive grows. Each variant gets a committed `attack-surface.md`.
- `test/new.sh` and `test/container.sh` gain a run without Rust on the PATH.
- `punk new` and `punk add db` generate no `.punk/host/` by default once C is
  the default; existing projects with `.punk/host/` keep working unchanged.
- The tutorial's "Install Rust" step disappears for server and TUI apps; the
  unikernel chapter keeps QEMU.
- Contributors still need Zig while Roc is the backend (ADR 0021). That is
  accepted.
- No change to ambit's API is needed for B. C needs the host crates to expose
  a stable entry that reads per-app data at startup; that is part of ADR 0023.
