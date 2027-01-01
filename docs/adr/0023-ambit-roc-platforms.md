# ADR 0023: ambit as the Foundation for Roc Platforms

- **Status**: Accepted (2026-12-11): option C, a `roc/` directory in the ambit repository
- **Context**: [ADR 0021](0021-keep-roc-as-backend.md) (Roc stays the backend), ambit's role (Rust host foundation; ambit does not depend on punk; deliberate API changes only), unikernel strategy ([#8](https://github.com/eelcoh/punk/issues/8), [ADR 0020 draft, #204](https://github.com/eelcoh/punk/pull/204))
- **Related**: [ADR 0022](0022-toolchain-simplification.md) (prebuilt hosts), [ADR 0009](0009-request-isolation.md) (request boundary), [ADR 0011](0011-linux-request-stack-overflow.md)

## Context

[ambit](https://github.com/eelcoh/ambit) is Roc's platform model in Rust:
apps have no ambient authority, every effect is a capability, the platform
owns `main` and the event loop. It has capability crates (`caps/*`),
platforms `cli`, `server` and `tui` with backends `native`, `sim` and
`hermit`, and `cargo-ambit` for checks and attack-surface reports. ambit
knows nothing about Roc or punk, and its `DESIGN.md` records "no new
language" as a decision for ambit's own apps.

punk keeps everything Roc-specific in its own `platforms/` directory:

| Part | Crate / files | Roc-specific? | punk-specific? |
| --- | --- | --- | --- |
| Roc value layout, allocator, request memory limit, trap handling | `platforms/roc-abi` (`punk-roc-abi`, ~1.7k lines) | yes | no (only names) |
| Platform APIs | `platforms/{cli,server,tui}/*.roc`, `main.roc` | yes | partly: `Db`, `Sim`, `punk__expects`, `Startup` serve punk features |
| cli host | `platforms/cli/host` (`punk-cli-host`), `platforms/cli/hermit` | yes | no |
| server host | `platforms/server/host` (`punk-server`) | yes | partly: limits from `capabilities.json`, `expect!` and simulation hooks |
| Postgres, Mongo, outbound HTTP | `platforms/server/{postgres,mongo,http}` | no (Rust APIs of `punk-server`) | partly: RLS session settings (`punk.user_id`), the raw-SQL guard tuned to punk's rules, the migration history guard (ADR 0017) |
| Hermit server stack | `platforms/server/hermit` (vendored patched crates) | no | no |
| tui host | `platforms/tui/host` (`punk-tui`) | yes | no |

All hosts depend on ambit by git rev, **in every deployment**: a server in a
Docker container or on a plain Linux/macOS machine runs on ambit's `native`
backend (`ambit-server`, locked down by `ambit-lockdown` in the generated
`src/main.rs`); the Hermit unikernel uses ambit's `hermit` wiring; a microVM
(#8) would be another backend of the same platform. ambit is not only for
unikernels. Eelco's question: should ambit move
towards Roc, with "a Roc platform for unikernels and microVMs" as one of its
goals, and a separate TUI platform next to it? A side benefit: plain Roc users
could use those platforms too.

Constraints:

- ambit's core API stays stable and changes only deliberately.
- ambit does not depend on punk.
- Roc's ABI moves with Roc's pre-1.0 releases; that churn must not reach
  ambit's core crates.
- punk's own guarantees (rules, RLS, migrations, capability manifest) stay
  enforced end to end.

## Options considered

### A. Keep everything in punk (status quo)

- *Pros*: no move; one repository per change.
- *Cons*: the Roc platforms are only usable through punk; ambit's unikernel and
  microVM work and punk's Roc hosts evolve in two places; the prebuilt hosts of
  ADR 0022 have no natural home outside punk.

### B. Merge the Roc layer into ambit's core workspace

- *Pros*: one place for all platform work.
- *Cons*: ambit's core would move with Roc's ABI and need a Roc compiler in its
  CI; violates the stability constraint. Rejected.

### C. A separate Roc layer, `ambit-roc`, inside the ambit repository (proposed)

A `roc/` directory in `eelcoh/ambit` with its **own** Cargo workspace,
version and release tags (`roc-v0.x.y`). It depends on ambit's core crates by
path; no core crate depends on it. It contains:

- `ambit-roc-abi`: today's `punk-roc-abi`, without punk in its name.
- Host crates `ambit-roc-cli`, `ambit-roc-server`, `ambit-roc-tui`, each with
  native, sim and Hermit wiring, and capability crates for Postgres, Mongo and
  outbound HTTP as generic Roc capabilities.
- Reference platform files (`.roc`) for plain Roc users: `cli`, `server`
  (container, unikernel, microVM) and `tui`.
- The prebuilt host libraries of ADR 0022, built in its CI.

- *Pros*: ambit gets "Roc platforms for unikernels and microVMs" as an explicit
  goal; the core stays Rust-only; the Roc layer is tested next to the core it
  uses, so a core change that breaks it shows up in the same PR.
- *Cons*: ambit's CI gains a job that needs a Roc compiler (it can download a
  released punk/Roc compiler rather than build one with Zig); host changes that
  also change punk's platform API need a PR in each repository.

### D. Same layer in a separate repository, `eelcoh/ambit-roc`

- *Pros*: ambit stays purely Rust and cargo, also in CI.
- *Cons*: one more repository to pin and release; core changes that break the
  Roc layer are found later.

## Decision

1. **ambit gets a Roc layer, `ambit-roc`, under `roc/` in the ambit repository
   (option C)**, with its own workspace, version and tags. ambit's core crates
   and their API are unchanged by this ADR and never depend on `ambit-roc`.
   If Eelco prefers ambit's repository to stay Rust-only, option D is the same
   design in its own repository.
2. **What moves from punk to `ambit-roc`:** everything that is about Roc and
   hosting, not about the punk language:
   - `roc-abi` (renamed `ambit-roc-abi`), including the request boundary of
     ADR 0009/0011 and the request memory limit;
   - the cli, server and tui host crates and the Hermit server stack;
   - the Postgres, Mongo and outbound HTTP capability crates, with their
     safety guards (parameterized queries only, the session-setting guard,
     Mongo operators only as data). The setting names they protect become
     configuration (`punk.*` is what punk configures);
   - the build of prebuilt hosts (ADR 0022).
3. **What stays in punk:** the language and everything punk-specific:
   - the translator, rules, query language, migrations and capability manifest
     (`punk.toml`, `capabilities.json`);
   - **punk's platform files** (`platforms/{cli,server,tui}/*.roc`), which
     add punk features on top of the generic ones (`Db` with RLS settings,
     `Sim`, `expect!` hooks, typed settings);
   - thin punk host crates that combine `ambit-roc` hosts with those features
     (limits from `capabilities.json`, test and simulation hooks, the migration
     history guard), plus `punk new` templates.
4. **punk's security guarantees stay punk's.** The raw-SQL session guard,
   the `punk.*` setting protection, RLS enforcement and the migration
   history guard remain part of punk's security model wherever their code
   lives. `docs/security.md` keeps describing them as punk's guarantees, and
   punk CI keeps running the security tests (guard fuzzing, RLS tests,
   session-setting tests) against the pinned `ambit-roc` rev on every pin
   bump.
5. **One ambit commit.** punk pins ambit core and `ambit-roc`; both pins
   must resolve to the same ambit commit, so one build never holds two copies
   of ambit core. `test/ambit.sh` checks that all ambit revs in punk are
   equal (useful already today, with several host crates pinning ambit).
6. **Versioning.** `ambit-roc` has two public surfaces: its Rust crate API and
   its `.roc` platform API. Both follow semver from `roc-v0.1.0` and change
   deliberately, like the core. Its Roc ABI follows the Roc commit that punk
   pins; each `ambit-roc` release names that commit, so plain Roc users know
   which compiler to use (pre-1.0 caveat).
7. **Plain Roc apps.** The `ambit-roc` platforms work for plain Roc apps,
   without punk. Such apps get only what the host enforces at runtime
   (capabilities the wiring grants, the request boundary and limits,
   parameterized SQL, the session-setting guard, Mongo operators only as
   data). They do **not** get punk's compile-time guarantees: literal SQL only
   (P301/P303), table and RLS rules (P401–P405), the capability manifest
   (P501/P502, `capabilities.json`) and the query IR of
   [ADR 0024](0024-query-ir-rendered-by-platform.md). `ambit-roc`'s
   documentation says so plainly; punk's guarantees apply to punk apps only.
8. **Platform goals of `ambit-roc`:** `server` as the main platform with three
   deployment targets (container, Hermit unikernel, microVM per #8 and the
   ADR 0020 spike), and separately `tui` and `cli`. Each backend implements the
   full platform contract, as ambit already requires. The microVM backend
   includes the OCI runtime that containerd's runc-v2 shim calls; every server
   binary carries it ([ADR 0020, one runtime in the app binary](0020-microvm-deployment.md#amendment-one-runtime-in-the-app-binary)).
9. **Migration in steps,** each a separate PR pair with punk CI green and the
   golden tests unchanged:
   1. move `roc-abi` (no behaviour change; punk pins `ambit-roc` by rev);
   2. move the server host and its capability crates;
   3. move the tui and cli hosts;
   4. build prebuilt hosts in `ambit-roc` (ADR 0022 spike).

## Consequences

- ambit's `DESIGN.md` gets a section on the Roc layer: ambit stays Rust-first
  for its own apps and offers Roc platforms as a separate, versioned layer.
- ambit's CI gets a job for `roc/` that downloads a pinned compiler; the core
  jobs stay as they are.
- punk's `platforms/` shrinks to `.roc` files and thin punk host crates; the
  `ambit` job in punk CI (`test/ambit.sh`) moves mostly to ambit.
- Changes that touch both a generic host and punk's platform API need two PRs
  (ambit first, then punk bumps the pin). Keeping punk-specific behaviour in
  punk keeps those rare.
- The ambit API watch continues: core API changes still need a deliberate
  decision; `ambit-roc` API changes need one too, recorded in ambit.
- Moving code into ambit is outside this ADR's PR; it starts only after Eelco
  accepts it, beginning with step 1.


## Amendment: punk-lang runtime name (2027-01-01)

Status: rename requested by Eelco in #512; repository transfers completed by
Eelco on 2027-01-01. Implementation and the package mapping await review.

The existing `eelcoh/ambit` repository is now `punk-lang/runtime`. Its Rust
packages adopt the `punk-runtime-` prefix in place of `ambit-`; the checking
tool becomes `cargo-punk-runtime` (`cargo punk-runtime`). Rust imports use
`punk_runtime_`. The tool's package metadata moves from
`[package.metadata.ambit]` to `[package.metadata.punk-runtime]` in the same
coordinated consumer update. This changes names and source locations only.
Capability boundaries, the core public operations, the separate `roc/`
workspace and usability without punk remain unchanged.

The existing Roc fork is now `punk-lang/roc`, retaining `punkroc` as its default
branch and its upstream fork association. Existing immutable revisions stay
valid through redirects. Consumers pin the reviewed runtime rename commit;
old commits cannot provide the renamed Cargo packages. No code or settings
are changed in `roc-lang/roc`.

Historical references above and in earlier ADRs retain their original names.
The transfer plan and full proposed package mapping are in
[organization-transfer.md](../organization-transfer.md).
