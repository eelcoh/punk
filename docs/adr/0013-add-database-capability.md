# ADR 0013: Add a Database Capability to an Existing Server

- **Status**: Accepted (2026-12-07)
- **Context**: [#128](https://github.com/eelcoh/punk/issues/128), robust JSON API priority #19, server scaffolding #127.

## Context

A database-free server can acquire persistence later. Recreating the project risks losing custom routes, settings and host wiring. A manual guide is useful for customized hosts but duplicates the generator and can drift.

## Options considered

- **Manual upgrade.** Supports customized hosts, but duplicates scaffold knowledge. Keep this as the fallback.
- **Regenerate the project.** Reuses the generator directly, but risks overwriting custom routes and configuration.
- **Merge arbitrary host edits.** Handles more projects automatically, but makes it difficult to establish that custom wiring still enforces the intended grants.
- **Plan changes against a scaffold baseline.** Reuses generated wiring and shows every change before applying it. Projects with divergent host files need a manual upgrade.

## Decision

Introduce `punk add db postgres|mongo`, using the same template inputs and rendering logic as `punk new server --db`. Implement Postgres first, then Mongo. The command plans changes, displays a diff and asks for explicit confirmation; `--yes` permits noninteractive application after the same validation. A noninteractive invocation without confirmation fails without writes. No ambit API changes.

Never modify user `.punk` source files. Preserve existing settings, limits, unrelated capabilities and routes. The command grants no table or collection access implicitly: explain how to declare permissions and use the database API from a handler. Existing Postgres RLS requirements and separate owner/application roles remain mandatory. Never insert credentials into source, manifest or output; use existing environment-variable conventions.

### Planning and ownership

Read the manifest to identify the server platform and its database configuration. Reject already configured, partially configured or ambiguous database setups with manual upgrade instructions.

New projects record the punk version and SHA-256 hashes of scaffold-owned files in `.punk/scaffold.lock`. Require the recorded version to match the running generator and verify affected scaffold-owned files against their recorded hashes before replacing them. For older generator versions, report the recorded version and direct the user to the manual guide. If a project predates the lock, render the current database-free scaffold with the project's app name and compare the affected files byte for byte. Continue when they match. For mismatches or unverifiable lock entries, show the diff and direct the user to the manual guide. Check newly generated paths for collisions and write or update the lock after a successful upgrade.

The lock records scaffold-owned templates. Compiler-produced schema and
capability reports can change after a normal `punk check --schema`, and
Cargo can refresh its lockfile. Exclude those artifacts from scaffold
verification. Plan their regeneration separately, preserving existing
migrations and re-resolving any existing Cargo lockfile for the new dependencies.

The planned file inventory is:

- `punk.toml`, with a targeted edit that preserves comments, settings, and unrelated capabilities.
- `.punk/host/Cargo.toml` and its Cargo lockfile when present, for the driver dependency.
- `.punk/host/src/{lib,main,hermit}.rs`, for connection and capability wiring on supported targets.
- `.punk/host/tests/punk.rs`, for the database-backed test runner.
- `src/schema.sql` for Postgres or `src/mongo.json` for Mongo, and `src/capabilities.json`, using the compiler's schema generation and capability reporting. Preserve existing migrations and refuse collisions.
- Preserve `README.md` and print where to find the database setup instructions.
- `.punk/host/unikernel.sh` for the Postgres settings. Mongo gets Hermit wiring only after #151 is verified.
- `.punk/scaffold.lock`, with hashes for the resulting scaffold-owned files.

### Applying changes

Validate the complete plan before writes. Display additions and removals, including generated files, with no secrets. Recheck source hashes immediately before applying to detect concurrent edits. Reject paths outside the project root and symlink escapes. Stage replacements and retain originals for rollback on ordinary write failures; do not claim cross-file crash atomicity. Report any incomplete rollback and the affected paths. Do not run migrations, contact databases or start services as a side effect of adding the capability.

## Consequences

- Compare normalized generated trees for `punk new server` followed by `punk add db postgres` and `punk new server --db postgres`, then repeat for Mongo. Compare scaffold-owned artifacts, excluding app names and intentionally untouched user source; verify user source independently byte-for-byte.
- Exercise a customized database-free server with custom routes, settings and unrelated capability declarations. Verify the plan and preservation after apply.
- Test refusal on edited generated files, partial configuration, duplicate invocation, missing or invalid lock entries, legacy scaffold matches and mismatches, symlink escape and concurrent modification. Test cancellation, noninteractive confirmation and rollback on injected write failures.
- Run compiler/schema checks and database-backed `expect!` tests with separate migration and application roles for Postgres; verify RLS is enforced and undeclared access is denied. For Mongo, use the existing replica-set test setup and verify collection permissions.
- Verify native and container scaffold parity; Hermit parity only where the corresponding database is supported.
