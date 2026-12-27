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

## Prebuilt server host spike (#211, draft measurements)

The prebuilt server release targets are Linux x86-64 and arm64 (musl) and
macOS arm64. The proposed Linux prebuilt archives are musl-only so the
resulting static server executable can run across Linux distributions.
The GNU probes measure the link approach against the existing GNU build.
The current release archives and Cargo source build still use their
existing toolchains. Following #247, macOS x86-64 remains a source-build target
with Rust. The release linker should detect the missing Intel macOS
prebuilt host before linking and direct users to the Cargo-backed source
build and `punk doctor`. The existing `Darwin-x86_64` case in
`test/setup.sh` still selects `x64mac` and `x86_64-apple-darwin` for source
builds.

The starting point is the locked per-app Cargo build of a fresh server
scaffold. On Linux x86-64 GNU with Rust 1.97.1, the default release profile
produced the following executable sizes. The dependency counts are distinct
packages in the normal target graph from `cargo tree --edges normal`,
including the generated app crate. They describe the resolved graph.
The shipped-code comparison will use the repository's attack-surface reports.

| Scaffold | Executable bytes | Packages in the normal graph |
| --- | ---: | ---: |
| HTTP | 1,035,600 | 53 |
| Postgres | 3,544,968 | 108 |

These are native GNU baseline measurements. The spike still needs equivalent
Linux musl and macOS baselines, prebuilt host results, and the no-Rust build,
test and container checks.

Reproduce the native Linux GNU comparison from the repository root with
`sh bench/server-host/linux-gnu.sh NEW_OUTPUT_DIRECTORY`. The script builds
the two checkout scaffolds in a scratch directory, prepares separate host
and app-data objects, measures wall time and size, and checks that omitting
the app-data object fails to link with the expected undefined symbols.
It also links a separate executable with each required payload empty and
checks that startup rejects it before entering the native server code.
Set `PUNK` to an absolute compiler path if the checkout binary is elsewhere.

One run with a warm shared dependency cache and fresh app directories gave
the following times from scaffold to executable, excluding scaffolding and
stripping. Both app timings include schema and capability checks. The
reusable host build is measured separately and excludes probe source preparation.

| GNU scaffold | Cargo app build | Reusable host build | App build with existing host |
| --- | ---: | ---: | ---: |
| HTTP | 12.21 s | 8.68 s | 1.67 s |
| Postgres | 24.54 s | 21.52 s | 1.57 s |

### Linux GNU link probe

For the release path, `punk build` would derive the capability report and
schema from the same checked app inputs used to compile the Punk archive.
It would enforce that derived capabilities are a subset of those declared
in `punk.toml` before emitting the app-data object. The linker would require
the app-data symbols, and the stable host startup entry would verify the
payload before starting the listener. Missing or invalid metadata would
fail the build or startup. Startup would apply Landlock and seccomp using
the validated policy before accepting requests. The release host would use
the stable crate entry described in ADR 0023. The probe rewrites the
scaffold with regular expressions to exercise the link on today's crate.

A scratch HTTP scaffold compiled its native host as a Rust static library
with a C `main` entry. The host build used an empty capability manifest and
did not compile a Punk app. A separate Punk build produced the app archive.
The system linker combined the two archives in a group with section
collection enabled. The resulting executable returned HTTP 200 on
`/hello` on a loopback socket.

| Linux x86-64 GNU HTTP artifact | Bytes before strip | Bytes after strip |
| --- | ---: | ---: |
| Per-app Cargo executable | 1,035,600 | 849,680 |
| Separately linked executable | 2,834,568 | 842,544 |

The host archive itself was 9,432,046 bytes before strip. The stripped
executables are within 1% of each other in this probe. The probe used the
system linker directly and did not exercise the release linker path,
per-app capability data, or Postgres. The loopback runner also lacked
Landlock, so the probe cannot validate filesystem and TCP confinement.

### Postgres app-data link probe

The Postgres host also linked as a separate GNU static archive. A 1,416-byte
object supplied the app's schema and capability report as read-only data.
The host archive was 18,460,158 bytes. With the same executable strip policy,
the prebuilt variant was 3,091,336 bytes and the per-app build was 3,109,016
bytes. The host uses the existing native TLS configuration and does not
embed credentials.

A second GNU executable linked the Postgres fixture from `test/container.sh`
with its generated schema and capability report. Against local Postgres
17.12 it applied schema version 1 with the owner connection and served
requests with a separate app role. `GET /items` started empty, `POST /items`
returned 201, and `GET /items/{id}` and a direct SQL query both confirmed
the inserted row. This run used loopback with TLS disabled. The runner
reported seccomp active and Landlock unavailable.

The Linux arm64 musl image smoke passed on the native ARM runner
([GitHub Actions](https://github.com/eelcoh/punk/actions/runs/49744350904/job/153262597846)).
The probe supplied the separately linked executable to the generated
Dockerfile's runtime stage and checked the nonroot image user, migration,
HTTP insert/read, and SQL persistence. This image run covers arm64 only.
The build stage still needs verification via the release CLI without
Rust. The container runner reported Landlock V8.

To repeat the database smoke test, run `sh bench/server-host/postgres-smoke.sh
GNU_PROBE_DIRECTORY` after the GNU comparison. Set `DATABASE_OWNER_URL` and
`DATABASE_URL` for an empty disposable database with a separate app role.
Use the same `PUNK` and `CARGO_TARGET_DIR` as the comparison and have `psql`
on `PATH`. The smoke script reuses the existing host archive and the same
fixture as the container test.

### Linux x86-64 musl HTTP link probe

Rust 1.97.1 built the Cargo baseline and the separate HTTP host archive for
`x86_64-unknown-linux-musl`. Punk built the app archive with
`--target=x64musl`. Zig CC linked the archives statically, grouping the
host, app, and Rust toolchain's self-contained `libunwind.a` and collecting
unused sections. Both stripped executables returned HTTP 200 with
`{"hello":"world"}` from `/hello` on loopback.

| Linux x86-64 musl HTTP artifact | Bytes after strip |
| --- | ---: |
| Per-app Cargo executable | 952,864 |
| Separately linked executable | 900,456 |

Cargo produced a static PIE and the separate link produced a non-PIE
executable. This manual link leaves the CLI release linker and the Linux
musl Postgres variant to be verified.

### Linux x86-64 musl Postgres link probe

The same static link procedure also linked the Postgres host with a
`punk build --target=x64musl` app archive and a separately compiled app-data
object. Rust 1.97.1 built both host variants. For ring's C code, the build
used Zig CC with the musl target, `CRATE_CC_NO_DEFAULTS=1`, and explicit
`-O3 -fPIC -fno-sanitize=all` release flags. This kept the C objects
compatible with the Cargo baseline's static PIE link.

| Linux x86-64 musl Postgres artifact | Bytes after strip |
| --- | ---: |
| Per-app Cargo executable (static PIE) | 3,173,016 |
| Separately linked executable (static non-PIE) | 3,071,656 |

The separately linked musl host also ran the shared Postgres container
fixture against local Postgres 17.12 on loopback with TLS disabled. It
applied schema version 1, returned 201 for an insert, and returned the
row on read. A direct SQL query confirmed persistence.

### Rust dependency footprint

For Linux x86-64 GNU, `cargo ambit report` produced identical shipping
tables for the per-app build and the prebuilt probe within each variant.
Ambit reports executable targets, so a scratch copy of each staticlib
manifest declared an empty reporting-only binary with the same dependencies,
features and lockfile. The binary was never built. Ambit's counts are
package-level estimates and do not measure which functions survive linking.

| GNU variant | Reported shipping crates (Cargo / prebuilt) | Reported external Rust lines (Cargo / prebuilt) |
| --- | ---: | ---: |
| HTTP | 44 / 44 | 269,133 / 269,133 |
| Postgres | 97 / 97 | 657,404 / 657,404 |

The complete Cargo normal dependency lists also matched per variant on
both Linux x86-64 targets, at 52 dependencies for HTTP and 107 for Postgres.
Keeping two archives per target preserves the narrower dependency set for
HTTP while allowing a Postgres host to ship its driver and TLS code. The
Postgres report exceeds the HTTP report's 10% margin on both measures, so
the probe does not use the broader archive for HTTP. Whether a shared
archive would retain comparable linked code after section collection has
not been measured.

The GNU Postgres smoke script also passed with `cargo`, `rustc` and
`rustup` absent from `PATH`. Given the previously built host archive, the
script generated the app, built its Punk archive, linked with the system C
toolchain, and verified migration and write/read against a fresh database.
This covers the manual app build using a prebuilt host. The generated
scaffold's regular `punk test` and release executable link still need
verification without Rust.

### Linux arm64 musl Postgres link probe

Rust 1.97.1 cross-compiled the Cargo baseline and host archive for
`aarch64-unknown-linux-musl`. The baseline used Rust's bundled LLD.
Zig CC compiled ring with the same explicit C flags as the x86-64 probe,
then linked the host, the `--target=arm64musl` app archive, app data, and
the Rust toolchain's `libunwind.a`. Both outputs were static AArch64
executables and were stripped with the same GNU AArch64 strip tool.

| Linux arm64 musl Postgres artifact | Bytes after strip |
| --- | ---: |
| Per-app Cargo executable | 2,683,320 |
| Separately linked executable | 2,684,472 |

The linked shared fixture applied schema version 1 against local Postgres
under QEMU user-mode emulation. QEMU returned ENOSYS for seccomp, and the
server stopped before listening. The HTTP smoke and confinement checks
still need a native ARM Linux runner.

For native ARM verification, `PUNK_SMOKE_MUSL=1` runs the shared smoke
script with an arm64 musl host. The Linux ARM CI step supplies a
disposable Postgres instance. The test checks that the linked app policy
permits inserts and reads while leaving DELETE ungranted. The native
GitHub ARM runner reached HTTP health with seccomp active but reported
Landlock V8. CI explicitly allows that reported degradation for the HTTP
smoke. Full Landlock V9 confinement from linked app data remains unverified
on any runner. A native smoke without the CI opt-in still requires full
lockdown and needs a runner with Landlock V9.

### Apple Silicon macOS link probe

On the native macOS 15 runner, the probe built both variants with the
Xcode linker, using the system libraries and frameworks reported by Rust.
The separately linked HTTP executable returned HTTP 200 from `/hello`.
Both sides used the same `strip -x` policy.

| macOS arm64 variant | Per-app Cargo bytes | Separately linked bytes |
| --- | ---: | ---: |
| HTTP | 587,888 | 586,488 |
| Postgres | 2,310,536 | 2,307,752 |

The timed run on macOS 15
([GitHub Actions](https://github.com/eelcoh/punk/actions/runs/49652165656/job/152963233266))
excluded scaffolding and stripping. Both app timings include schema and
capability checks. The reusable host build excludes probe source preparation.

| macOS arm64 variant | Cargo app build | Reusable host build | App build with existing host |
| --- | ---: | ---: | ---: |
| HTTP | 24.366 s | 7.303 s | 2.676 s |
| Postgres | 35.813 s | 15.677 s | 1.859 s |

The Apple Silicon job also verified that linking fails when an app-data
symbol is missing and that startup rejects empty capabilities and schema
payloads. The shared Postgres fixture is linked with the same host archive
and runs against a temporary Postgres 16 server from
`PUNK_MACOS_POSTGRES_BIN`. On the native macOS runner, the server applied
schema version 1, served requests with a separate app role, and passed
the HTTP insert/read and direct SQL persistence checks
([GitHub Actions](https://github.com/eelcoh/punk/actions/runs/49710561803/job/153129889263)).

The Apple Silicon probe also builds separate test-host archives from the
existing scaffold simulation harnesses. The test archives enable the
`sim` feature and enter the harness directly after checking the linked
app data. The runtime archives use their existing features. The probe
links the tests against the checked Punk app archive and runs them with
only the system directories on `PATH`. The Postgres test run requires
the disposable database. These checks exercise the test executable
directly. Project-level `punk test` integration still needs verification.

### Opt-in project linker

The spike selects a bundle when `PUNK_PREBUILT_SERVER_HOSTS` is set to
its root. The project CLI selects the HTTP or Postgres variant from
`punk.toml`. Each target and variant has separate build and test archives.
The linker regenerates and checks app metadata, builds the Punk archive,
and links the matching native host using the target C toolchain. The
ordinary project commands continue to use Cargo by default. The Apple
Silicon job prepares both archive kinds and exercises the project
commands with Cargo and Rust outside `PATH`.

The opt-in currently takes its archives from a developer-supplied bundle.
A distributed bundle must be authenticated as part of the verified release
archive or against a release checksum list or signature before linking.
On Linux the probe uses external Zig as the C linker and requires the
bundle's musl unwind archive. Shipping Zig with punk-lang is outside this
spike. A Rust-free Linux distribution of this path would depend on
separately installed Zig unless a future release bundles its linker.
`punk run` uses Cargo even when the opt-in variable is set.

On Apple Silicon, the normal `punk test` (HTTP and Postgres) and
`punk build` (Postgres) passed with only system directories on `PATH`.
The built Postgres app also passed its database smoke
([GitHub Actions](https://github.com/eelcoh/punk/actions/runs/49860062264/job/153680126048)).

### Hosted symbol check at link time (#504)

Roc emits references to platform hosted functions as weak externals (`w` in
`nm`), so a host that omits a hosted function (for example an older host lacking
`roc_secret_sign_hmac_sha256`) still links and crashes at the call.
`punk-project hosted-symbols <server|tui>` lists the 6 core runtime hooks plus
every key declared in `hosted { ... }` of `platforms/<name>/main.roc`.
`tools/new/build.rs`, `test/server-abi/build.rs`, and
`examples/embed/ui/.punk/host/build.rs` generate `$OUT_DIR/hosted_symbols.rs`
containing a `#[used]` table of `unsafe extern "C" fn()` pointers to every
listed symbol, included from `lib.rs` (or `roundtrip.rs`) and touched in
`init()` via `core::hint::black_box`. Unlike `-Wl,-u,<sym>` (which `rust-lld`
silently accepts when an app does not reference the symbol) or
`cargo:rustc-link-arg` (which does not propagate through an `rlib`), the
`#[used]` table fails at link time on every linker and for downstream
embedders even when the app does not call the missing function yet.
`oldest_host` in `project_cli.zig` remains only for pre-v0.1.13 offline hosts
and non-symbol ABI changes (query IR, frame versions).

## Linux release compatibility (#519)

Linux x86-64 and arm64 release tools use one glibc floor: **2.36** (Debian
12). The release builds the Zig compiler and helpers, the standalone Rust
Postgres renderer and the Rust microVM runtime in a pinned Bookworm build
image. Zig also receives an explicit `*-linux-gnu.2.36` target. No artifacts
from a newer host sysroot are reused. The CLI host remains static musl, as
do the proposed prebuilt server hosts; this does not change the spike or
per-app Cargo build decisions above. The app Dockerfile remains unchanged.

`install.sh` rejects older or missing glibc before changing the install.
`tools/release/linux.sh` builds on each native architecture, then runs
`tools/release/try.sh --linux-smoke` in a clean Debian 12 container without
Rust or Zig: installed version, compiler startup, a fresh CLI app's build,
run, tests and formatter, and startup of both Rust release tools. The same
check runs in PR CI and before publishing a release.
