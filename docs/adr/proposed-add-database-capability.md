# ADR: Add a Database Capability to an Existing Server

- **Status**: Proposed
- **Context**: [#128](https://github.com/eelcoh/punk/issues/128), robust JSON API priority #19, server scaffolding #127.

## Context

A database-free server can acquire persistence later. Recreating the project risks losing custom routes, settings and host wiring. A manual guide is useful for customized hosts but duplicates the generator and can drift.

## Decision

Introduce `punk add db postgres|mongo`, using the same template inputs and rendering logic as `punk new server --db`. Implement Postgres first, then Mongo. The command plans changes, displays a diff and asks for explicit confirmation; `--yes` permits noninteractive application after the same validation. A noninteractive invocation without confirmation fails without writes. No ambit API changes.

Never modify user `.punk` source files. Preserve existing settings, limits, unrelated capabilities and routes. The command grants no table or collection access implicitly: explain how to declare permissions and use the database API from a handler. Existing Postgres RLS requirements and separate owner/application roles remain mandatory. Never insert credentials into source, manifest or output; use existing environment-variable conventions.

### Planning and ownership

Read the existing manifest and identify the server platform, selected database and scaffold version. Derive a baseline for generated files from the original scaffold or verified generator provenance; if provenance is missing or a file differs from its expected baseline, show the proposed change and refuse rather than overwrite. Reject an already configured database or partially configured/ambiguous state, with a diagnostic and manual upgrade instructions. Do not silently migrate between database engines.

Plan a targeted manifest edit preserving unrelated entries and comments; add only the database capability structure required by the generator. Plan host dependencies and connection wiring under `.punk/host`, database-backed test runner configuration, initial empty migration/schema artifacts and any deployment wiring that the equivalent new-project scaffold provides. Recompute capability reports using the existing compiler/schema generation path; do not fabricate permissions or overwrite user-maintained migrations. Exact file inventory must be established against the generator during implementation. Do not promise Mongo on Hermit before #151 is verified.

### Applying changes

Validate the complete plan before writes. Display additions and removals, including generated files, with no secrets. Recheck source hashes immediately before applying to detect concurrent edits. Reject paths outside the project root and symlink escapes. Stage replacements and retain originals for rollback on ordinary write failures; do not claim cross-file crash atomicity. Report any incomplete rollback and the affected paths. Do not run migrations, contact databases or start services as a side effect of adding the capability.

### Alternatives

- Manual upgrade only: preserves flexibility but duplicates scaffold knowledge and increases drift. Keep it as the fallback for customized hosts.
- Regenerate the project: simpler implementation but risks overwriting user work; rejected.
- Automatically merge arbitrary edited host code: difficult to establish semantic safety; rejected for the first version.

## Consequences and verification

- Compare normalized generated trees for `punk new server` followed by `punk add db postgres` and `punk new server --db postgres`, then repeat for Mongo. Compare scaffold-owned artifacts, excluding app names and intentionally untouched user source; verify user source independently byte-for-byte.
- Exercise a customized database-free server with custom routes, settings and unrelated capability declarations. Verify the plan and preservation after apply.
- Test refusal on edited generated files, partial configuration, duplicate invocation, missing provenance, symlink escape and concurrent modification. Test cancellation, noninteractive confirmation and rollback on injected write failures.
- Run compiler/schema checks and database-backed `expect!` tests with separate migration and application roles for Postgres; verify RLS is enforced and undeclared access is denied. For Mongo, use the existing replica-set test setup and verify collection permissions.
- Verify native and container scaffold parity; Hermit parity only where the corresponding database is supported.

This ADR proposes the workflow, not an implemented feature. The customized-server experiment and exact generator inventory remain to be validated before implementation is accepted.
