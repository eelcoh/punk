# ADR 0024: Query Pipelines as Typed Data, Rendered by the Platform

- **Status**: Accepted (2026-12-11): direction fixed; work starts after the robust-API items
- **Context**: Query language (roadmap B, `src/punk/query.zig`), robust JSON API on Postgres **and** Mongo ([#19](https://github.com/eelcoh/punk/issues/19)), security model (`docs/security.md`, rules P303/P401–P405)
- **Related**: [ADR 0023](0023-ambit-roc-platforms.md) (where the database capabilities live), [ADR 0017](0017-migration-history-and-schema-version-guard.md) (migrations), [ADR 0004](0004-deploy-capability-grants.md) (capability-derived grants)

## Context

A punk query is a pipeline on a declared `table`:

```
findLink id =
    links
        |> Db.filter (fn link = link.id == id)
        |> Db.first
```

Today the translator (`src/punk/query.zig`, ~1.9k lines) sees the whole
pipeline at compile time and emits three things into the generated Roc code:
the SQL text (`SELECT id, url, created FROM links WHERE id = $1 LIMIT 1`),
the parameters typed by the column they meet (`Db.param_text(id)`), and a
decoder for the rows. The host receives `(settings, params, sql)` through
`Postgres.run_host!`, prepares the statement once per connection and runs it.
It also scans SQL text for session changes (`SET`, `set_config`, `UESCAPE`,
...) because the same path serves the raw-SQL escape hatch (`Sql.query`,
P303). The compiler also writes `schema.sql` with tables, row-level security
policies and grants, and checks migrations (P405).

Mongo works differently: `Filter` and `Update` values are built at runtime
from punk functions as `Bson.Node` lists, and the host turns them into
Mongo's operators. The pipeline DSL does not target Mongo.

Eelco asked whether the SQL generation could move into the platform, so that
program and platform exchange the typed punk query instead of SQL.

Two facts shape the answer:

- **The lambdas must still be compiled at compile time.** `fn link =
  link.id == id` is a Roc closure at runtime; neither the host nor a library
  can look inside it. Only the translator can turn it into a predicate. So
  "moving SQL generation to the platform" means changing **what the
  translator emits**: a typed query value instead of SQL text.
- **The compile-time checks must stay.** Unknown columns, type mismatches,
  operations the policy forbids (P401–P404), migration checks (P405),
  `schema.sql` with RLS, and `capabilities.json` are why the query language is
  safe. They all stay in the compiler.

## Options considered

### A. Keep SQL text (status quo)

- *Pros*: simple; no runtime cost; the SQL is visible in golden tests.
- *Cons*: Postgres dialect knowledge lives in Zig, while the drivers and their
  guards live in Rust; Mongo needs a different DSL; the host can only reason
  about a query by scanning text.

### B. Emit the query as Roc values (a tag-union AST) that cross the ABI

- *Pros*: fully typed on both sides.
- *Cons*: recursive tag unions across the C ABI make `roc-abi` much larger and
  tie it to Roc's layout for those types, which moves with Roc; the AST is
  built for every request. Rejected.

### C. Emit a versioned query IR as a compile-time constant; the host renders it (proposed)

The translator still checks and compiles the pipeline, including the
lambdas, but its output is a canonical, versioned description of the query
(the **query IR**: tables, joins, column references, predicates, ordering,
limits, grouping, inserts/updates/deletes, and numbered parameter slots), as a
constant string in the binary. Parameters cross the ABI exactly as today. The
host parses the IR once, validates it against the app's compiled schema, renders
it for its dialect, and caches the result.

- *Pros*: dialect knowledge in one place, in Rust, next to the driver and its
  guards; the same pipeline can target Mongo later; the host knows each query's
  structure (tables, columns, operation), which helps grants and auditing;
  the ABI does not change (a string and the existing parameter list).
- *Cons*: a second representation to specify and version; a Rust renderer and
  IR parser to write and fuzz; SQL is no longer visible in the translator's
  output, so tests and `punk review` need the renderer to show it.

### D. Emit both IR and SQL

- *Cons*: dialect knowledge in two places again. Only acceptable as a
  temporary step during migration (see below).

## Decision

Adopt **option C**, in two stages, **after** the current robust-API items.

### The IR

- Produced only by the compiler, embedded as a constant per query site, with a
  version tag. A small specification lives in `docs/query-ir.md`.
- **Values never appear in the IR.** Every value from the program is a
  numbered parameter slot with its column type; the host binds them as
  parameters (`$1`, ...). There is no way to put a value into SQL text.
- **Identifiers are checked twice.** The compiler only emits tables and columns
  the app declares; the host also checks every identifier against the
  declared schema and quotes it when rendering. `capabilities.json` does not
  contain the schema today, so the compiler adds the declared tables and
  columns (and the query list below) to it; the host does not parse
  `schema.sql`. An IR that names
  anything else is refused (defense in depth: the IR is not attacker
  controlled, but it crosses a boundary).
- The IR has no raw-SQL node. The raw-SQL escape hatch (`Sql.query`, P303)
  stays a separate path with its existing text guard.
- RLS stays in the database: `schema.sql` (policies, grants) is still written
  by the compiler, and `Db.runAs!` still sets the user fields as transaction
  settings.

### Validation, rendering and caching

- The compiler lists every query IR of the app in `capabilities.json`. At
  startup, the host parses, validates against the schema and renders all of
  them, and refuses to start on any failure, like a migration error. A bad or
  unsupported IR never waits for the first matching request in production.
  The same list gives auditing the full set of queries the binary can run,
  which supports ADR 0004's capability-derived grants.
- Rendered SQL is cached by IR content hash and reuses the existing
  per-connection prepared-statement cache. The cost per request is a hash
  lookup.
- The renderer lives in the Postgres capability crate (in `ambit-roc` per
  ADR 0023). A small `punk-render-query` entry point (or a test helper) prints
  the SQL for an IR, so golden tests and `punk review` can still show it.

### Stage 1: Postgres parity

- The translator emits IR; the Rust renderer must produce **byte-identical
  SQL** to today's translator for every query in the golden tests, examples
  and benchmark apps. During this stage the translator emits both (option D)
  and CI compares them. The corpus also runs through the other hosts that
  run queries: the `expect!` test host (`punk test`) and the K5 simulation
  backend render or interpret the same IR. When they agree on the whole corpus, SQL emission is
  removed from `query.zig`.
- The IR parser and renderer are fuzzed (`test/fuzz/`), like the SQL guard.

### Stage 2: Mongo from the same pipeline

- A defined subset of the pipeline DSL (filter, map, sort, take/drop, insert,
  update, delete; joins and grouping later) renders to Mongo commands.
- The target database is known at compile time (`punk.toml` capabilities), so
  a pipeline that uses something the target can't do is a compile error with a
  rule code, not a runtime surprise.
- Mongo has no row-level security. Enforcing table policies on Mongo means the
  host adds the policy predicate to every filter. That is new
  security-critical code and gets its own ADR before stage 2 starts. That
  ADR is a hard gate: no Mongo rendering of the pipeline DSL is merged without it.

## Consequences

- No ABI change; `Db.Query` keeps its shape with the IR in place of the SQL text.
- `query.zig` keeps its checking half and loses its SQL-writing half after
  stage 1. Roughly: a few hundred lines of IR emission replace the SQL emitter;
  the Rust side gains an IR parser, a validator and a renderer, with tests and
  fuzzing.
- `punk review` and the golden tests show rendered SQL through the renderer.
- The query DSL becomes the common way to reach Postgres and, after stage 2,
  Mongo; the `Filter`/`Update` API stays for Mongo features outside the subset.
- If ADR 0021 is ever reversed (own compiler in Rust), the renderer and IR are
  reused as they are.
- Start is gated on the robust-API order (request isolation follow-ups, #92,
  Mongo on Hermit); this ADR only fixes the direction.
