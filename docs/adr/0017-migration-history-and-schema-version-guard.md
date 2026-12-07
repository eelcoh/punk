# ADR 0017: Migration Source History and Newer-Schema Startup Guard

- **Status**: Accepted (2026-12-05; implemented in [#145](https://github.com/eelcoh/punk/pull/145); closes [#141](https://github.com/eelcoh/punk/issues/141))
- **Context**: Database versioning and rollback safety ([#141](https://github.com/eelcoh/punk/issues/141)), server Postgres platform (`src/punk/migrate.zig`, `src/punk/roc/cli.zig`, `platforms/server/postgres`)

## Context

In punk-lang, database schema changes are written as typed `migrate` and `remove table` directives in an application module. Running `punk check --schema` turns those directives into the next append-only version of `schema.sql`, after which the directives are removed from the live `.punk` module (rule `P405` reports an error if they stay in active source once `schema.sql` matches).

Issue [#141](https://github.com/eelcoh/punk/issues/141) identified two gaps in that workflow:

1. **Disappearing migration intent**: Removing `migrate` and `remove table` from active code left only generated SQL in `schema.sql`. Humans and agents auditing a project could no longer read the original typed punk migration (for example, why Notes v2 backfilled `created = Time.millisToPosix 0` on existing rows) without digging through git history.
2. **Unsafe app rollbacks against newer schemas**: `Owner::migrate` in `platforms/server/postgres/src/lib.rs` verified only the checksums of versions bundled with the starting binary. Starting an older executable (such as Notes v1) against a database already at a newer version (v2, where `created timestamptz NOT NULL` has no default) passed startup checks and began serving requests, only to fail on live `POST /notes` inserts.

Constraints:

- `schema.sql` must remain the single executable, append-only Postgres schema history; existing SQL-only versions must remain valid without trying to reconstruct source that was never saved.
- Generation must remain deterministic and safe against interrupted writes or concurrent runs: re-running `punk check --schema` after dropping active directives must be a no-op, and a conflicting migration record must never be overwritten silently.
- Rolling back an application binary must never run destructive reverse SQL automatically against a production database.

## Options considered

### 1. Preserving migration source

#### A. Keep `migrate` directives permanently inside active `.punk` modules

- *Pros*: Keeps migration code right next to the `table` declaration with no extra directory.
- *Cons*: Accumulates historical one-shot transforms inside live application source; old `migrate` functions stop type-checking once later versions reshape the row record again.

#### B. Rely on git history or reconstruct punk source from `schema.sql`

- *Pros*: No additional generated files in the repository.
- *Cons*: Git history is detached from the checked-out working tree and awkward to inspect per schema version; reverse-translating SQL back into punk expressions is lossy and unnecessary for existing SQL-only versions.

#### C. Archive `migrate` and `remove table` directives in `migrations/NNNN.punk` with the SQL version's SHA-256 (chosen)

- `punk check --schema` writes two artifacts from the same compilation (`src/punk/migrate.zig`, `src/punk/roc/cli.zig`):
  1. It appends `-- punk version N` to `schema.sql` (unchanged executable history).
  2. Whenever the version came from `migrate` or `remove table` directives, it writes `<source-dir>/migrations/<NNNN>.punk` (four-digit zero-padded version) containing header comments with the version number and the lowercase hex SHA-256 of the generated SQL version (trimmed of trailing whitespace to match the Postgres host's `punk_schema.sha256` hash), followed by the original directives verbatim.
- Active `.punk` source still removes the directives once recorded (rule `P405` unchanged), keeping application code clean. Existing SQL-only versions in `schema.sql` stay valid as-is.
- Safe publishing (`src/punk/roc/cli.zig`): `writeSchema` acquires an exclusive lock on existing `schema.sql` and re-verifies that it has not changed concurrently. It publishes `migrations/NNNN.punk` atomically (`createFileAtomic` + `link`) **before** atomically replacing `schema.sql`. After an interrupted SQL write, re-running `punk check --schema` reuses an existing byte-identical archive; if an existing `migrations/NNNN.punk` has different contents, generation fails and leaves both files untouched.
- *Pros*: Preserves exact typed migration intent in the checked-out tree; cryptographically ties each source archive to its exact SQL version; keeps active `.punk` files clean; handles interrupted writes idempotently without overwriting conflicting history.
- *Cons*: Adds a committed `migrations/` directory next to `schema.sql` (outside active app imports) that developers commit alongside `schema.sql`.

### 2. Handling app rollbacks against a newer database schema

#### A. Automatically generate and run reverse ("down") SQL migrations on rollback

- *Pros*: Lets an older binary downgrade the schema automatically in simple additive cases.
- *Cons*: Destructive migrations (dropped columns or tables, transformed or backfilled data) cannot be reversed safely without data loss; tying schema destruction to an application rollback makes rollback dangerous.

#### B. Keep allowing older binaries to start against newer schemas

- *Pros*: Zero host changes; allows older binaries to run if the newer schema happens to be backwards-compatible.
- *Cons*: Fails silently at startup and breaks live traffic whenever a newer schema adds a `NOT NULL` column without a default, renames/removes a column, or tightens a constraint.

#### C. Refuse to start when the database schema is newer than the app's bundled schema (chosen)

- In `platforms/server/postgres/src/lib.rs`, `Owner::migrate` wraps both initial setup and each version check in a transaction holding `pg_advisory_xact_lock(707275)` and runs `refuse_newer_schema`, checking `SELECT COALESCE(MAX(version), 0) FROM punk_schema`.
- When `actual > expected`, startup fails before listening with error code `P0405` and an actionable message naming both versions: start an app built for version `actual`, or recover a database at version `expected` before starting the older app.
- Database recovery (a tested backup restore or a forward recovery migration with a source for lost data) is separated explicitly from application rollback, as documented in `docs/tutorial/src/migration.md`.
- *Pros*: Fail-fast protection before the first request; prevents partial runtime failures and data corruption; avoids automated destructive downgrades; handles concurrent server startups safely via the advisory lock.
- *Cons*: Rolling back across an incompatible schema change requires either restoring/recovering the database separately or using an explicit expand-and-contract rollout where both versions are verified against the shared schema; binaries built before [#145](https://github.com/eelcoh/punk/pull/145) lack the guard and still need a deployment preflight check against `punk_schema`.

## Decision

Adopt **1C** and **2C**:

1. `punk check --schema` preserves the original `migrate` and `remove table` directives in `<source-dir>/migrations/NNNN.punk` with the version's SQL SHA-256 alongside `schema.sql`, using locked, atomic writes that reuse an identical record after an interrupted SQL write and refuse any conflicting record. Existing SQL-only versions remain valid.
2. The Postgres server host refuses to start with `P0405` whenever `MAX(version)` in `punk_schema` is greater than the app's bundled schema version, keeping application rollback separate from database recovery.

## Consequences

- Every new migration version generated from punk directives leaves a readable, checksum-linked record in `migrations/NNNN.punk` committed alongside `schema.sql`, while active `.punk` modules stay free of historical migrations.
- Rolling back a server binary built with this guard against a newer Postgres schema exits cleanly before binding its listener with `P0405`, instead of failing live requests.
- `test/migration-history.sh` (run in `test/ci.sh compiler`) verifies source archiving, checksums, idempotent re-runs, interrupted-write recovery, and conflicting-record refusal; Postgres host and Notes tests verify live `P0405` rejection on v1-against-v2 startups.
- `docs/tutorial/src/migration.md` and `skills/punk-migration/SKILL.md` document committing `migrations/NNNN.punk` and separating app rollback from database recovery.
- Open follow-ups:
  - Already-released binaries built before [#145](https://github.com/eelcoh/punk/pull/145) do not contain the startup guard and require a deployment preflight comparing their bundled schema version against `punk_schema`.
  - Zero-downtime dual-version rollouts (expand-and-contract patterns such as temporary column defaults verified against two app versions) are currently manual operational workflows rather than first-class punk migration syntax.
  - Equivalent schema-version guarding for Mongo or future database backends (see [#162](https://github.com/eelcoh/punk/issues/162) for remaining server platform capabilities) if/when those backends gain schema migrations.
