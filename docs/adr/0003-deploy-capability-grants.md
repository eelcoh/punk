# ADR 0003: Capability-Derived Postgres Grants and Pinned Container Builds

- **Status**: Proposed (implements [#103](https://github.com/eelcoh/punk/issues/103); builds on [#92](https://github.com/eelcoh/punk/issues/92) and [#105](https://github.com/eelcoh/punk/pull/105))
- **Context**: Security model T5 & T8 (`docs/security.md`), Track 4 production deployment hardening

## Context

`punk-lang` already derives a machine-readable `capabilities.json` from every app (`punk check --schema`) listing the exact Postgres tables and operations (`read`, `insert`, `update`, `delete`) that compiled code performs, and enforces them at compile time against `punk.toml` (rule P501). However, two gaps remained between compile-time declarations and deployed servers:

1. **Blanket Postgres grants**: `tools/new/server` and all Postgres example servers still called `Owner::grant(&app_role)`, granting `SELECT, INSERT, UPDATE, DELETE` on *all* tables (including tables created later via `ALTER DEFAULT PRIVILEGES`), and `punk_server_postgres::testing::{database,simulation}` did the same—so neither deployed apps nor specs enforced table-level least privilege in Postgres.
   - In addition, `src/punk/rawsql.zig` did not record `update` for `ON CONFLICT ... DO UPDATE` or `FOR [NO KEY] UPDATE` / `FOR [KEY] SHARE`, nor `read` for `INSERT ... RETURNING`, so raw SQL that compiled could fail at runtime with Postgres `42501` (`insufficient_privilege`) once least-privilege grants were enabled.
2. **Unverified `curl | sh` in container builds**: `tools/new/server/Dockerfile` fetched `install.sh` by tag from `raw.githubusercontent.com` and piped it straight into `sh`. Although `install.sh` verifies the release tarball against `SHA256SUMS`, an upstream tag move could replace `install.sh` itself before verification ran.

## Options Considered

### Postgres Role Grants

- **Option A: Derive role `GRANT`s from embedded `capabilities.json` at startup and in specs (chosen)**
  Embed `capabilities.json` via `build.rs`, call `Owner::grant_from_capabilities(&app_role, CAPABILITIES)` in every server's `main.rs` and `hermit.rs`, and exercise the same path in `testing::{database,simulation}_with_capabilities`. Fail closed (`P0502`) when `capabilities.json` lacks a non-empty `"platform"` field (catching `{}` from a missing file instead of silently revoking all privileges). Record `DO UPDATE`, `FOR UPDATE`/`FOR SHARE`, and `RETURNING` in `src/punk/rawsql.zig` so compile-time capabilities match Postgres's exact runtime privilege rules.
  - *Pros*: Single source of truth (`punk.toml` -> `capabilities.json` -> Postgres `GRANT`s); zero extra config for app authors; revokes default privileges on tables added later; specs catch privilege mismatches before deployment.
  - *Cons*: Requires running `punk check --schema` after adding tables/operations (already required for `schema.sql` and checked by CI).

- **Option B: Keep blanket `Owner::grant` and rely solely on P501 + RLS**
  - *Pros*: No coupling between `capabilities.json` and SQL `GRANT`s.
  - *Cons*: Violates defense-in-depth (T5): a bug in raw SQL, the translator, or the ABI could touch tables or operations the app never declared, even with RLS enabled.

- **Option C: Generate static `GRANT` statements inside `schema.sql`**
  - *Pros*: Applied automatically by `Owner::migrate`.
  - *Cons*: App role names vary by deployment (`DATABASE_URL`), so static role names do not belong in `schema.sql`, and revoking removed operations would require extra migration versions.

### Container `install.sh` Verification

- **Option A: Pin both `PUNK_VERSION` and `PUNK_INSTALL_SHA256` in `Dockerfile`, failing closed if unset (chosen)**
  `tools/new/new.sh` populates `PUNK_VERSION` and `PUNK_INSTALL_SHA256` (from `git show <tag>:install.sh` in the repo or `share/punk/new/install-sha256` in releases built by `tools/release/package.sh`). The `Dockerfile` refuses an empty checksum, downloads `install.sh`, verifies it with `sha256sum -c -`, and only then runs it (which in turn verifies the release tarball against `SHA256SUMS`).
  - *Pros*: Eliminates unverified `curl | sh`; works offline with `PUNK_ARCHIVE` or online with releases; zero extra tooling in the build image.
  - *Cons*: Updating `PUNK_VERSION` in an existing app's `Dockerfile` also requires updating `PUNK_INSTALL_SHA256` (by design—prevents silent tag swaps).

- **Option B: Vendor `install.sh` into every scaffolded app repository**
  - *Pros*: No network fetch for the installer script.
  - *Cons*: Duplicates shell code into every user repo and drifts from releases.

## Decision

Adopt **Option A** for both:

1. Wire `Owner::grant_from_capabilities(&app_role, <crate>::CAPABILITIES)` into `tools/new/server` (`main.rs` and `hermit.rs`) and every Postgres example server, scaffold an initial `capabilities.json` in `punk new server`, refuse manifests without `"platform"` in `grant_from_capabilities`, record `DO UPDATE` / `FOR UPDATE` / `FOR SHARE` / `RETURNING` in `src/punk/rawsql.zig`, and run all Postgres example specs and `expect!` simulations through `testing::{database,simulation}_with_capabilities`.
2. Pin `PUNK_INSTALL_SHA256` alongside `PUNK_VERSION` in `tools/new/server/Dockerfile`, failing closed if unset or mismatched, and package `install-sha256` in `tools/release/package.sh`.

## Consequences

- **Defense-in-depth in Postgres (T5)**: Every Postgres app role holds only the exact table operations declared in `capabilities.json`, with no default privileges on future tables, verified by every spec and simulation run.
- **No silent lockouts**: Missing `capabilities.json` (`{}`) fails loudly at startup with `P0502` instead of silently revoking every privilege and failing with runtime `42501` errors.
- **Hardened container builds (T8)**: `install.sh` is checksum-verified before execution; remaining supply-chain work (such as pinning release `SHA256SUMS` or base image digests) stays tracked in `docs/security.md`.
