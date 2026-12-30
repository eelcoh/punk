# ADR 0024: Query Pipelines as Typed Data, Rendered by the Platform

- **Status**: Accepted (2026-12-11): direction fixed; work starts after the robust-API items
- **Amended**: Composite table keys (accepted 2026-12-30, [#572](https://github.com/eelcoh/punk/issues/572)); see [amendment](#amendment-composite-table-keys).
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


## Amendment: composite table keys

- **Status**: Accepted 2026-12-30 by Eelco ([acceptance confirmation](https://github.com/eelcoh/punk/pull/649#issuecomment-8230299761)).
- **Context**: [#572](https://github.com/eelcoh/punk/issues/572), [Direction](https://github.com/eelcoh/punk/issues/572#issuecomment-8155439656), [ADR-only Todo scope](https://github.com/eelcoh/punk/issues/572#issuecomment-8156056708).
- **Scope**: Design and implementation contract only. The accepted decisions above remain in force. No syntax, API or backend support described below is implemented by this document.

### Context and source audit

punk tables currently have only one key column. Join and child tables often
have a natural identity spanning several columns: a member in a group, a
line in an order, a tag on an item, or one row per user per day. They need a
synthetic concatenated text key to express that identity today. A policy
checking such a key can also need an independently supplied text copy of an
id, repeating a consistency obligation in the application.

Letting the database enforce the component columns together makes composite
identity a general table feature. The application still chooses its domain
model, policies and any transition from a synthetic key; none of those
application-specific decisions becomes part of punk.

At main `c27b6ec0`:

- `src/punk/query.zig` stores a table key as one optional column index,
  emits an inline primary key, and forbids updating that column. Left-join
  absence checks use that non-nullable key column as a presence witness.
- `src/punk/llms.txt` documents filter pipelines followed by `Db.first`,
  `Db.update` or `Db.delete`; there is no dedicated full-key lookup API.
  Nominal single-tag scalar wrappers are storable; general enums are not.
- `src/punk/migrate.zig` snapshots one key and can drop/add a primary key
  during an explicit migration. The [architect clarification](https://github.com/eelcoh/punk/issues/572#issuecomment-8223821149)
  preserves that behavior for composite keys: refuse an undeclared schema
  change, allow an explicit migration subject to database constraints.
- `docs/query-ir.md` and the Postgres renderer specify IR v1, typed parameter
  slots and startup validation. `postgres_schema` describes column types,
  not an ordered primary-key list.
- Mongo uses its separate collection/Filter/Update API and already has
  compound `Mongo.unique` declarations. Table pipelines and their policies
  still require the separate stage-2 policy ADR mandated above. A compound
  index alone does not provide table-policy enforcement.

### Options considered

1. **Keep the synthetic text key, add UUID casts in policies.** This leaves
   two representations of identity and the policy consistency problem.
2. **Generate a surrogate id and add a separate uniqueness annotation.**
   Useful in other domains, but makes such tables carry an id it does not
   need and adds another declaration just to express its actual identity.
3. **An ordered composite primary key and a named key record (chosen).**
   Keep identity in its own typed columns. A record names the components
   at call sites; the compiler orders them by the table declaration.

### Decision

Choose option 3.

#### Declaration and types

One `key` line contains one or more distinct column names. Existing
`key id` remains valid; `key group member` is a two-column key, ordered as
written even when row fields are declared in another order. No implicit
key, nested key, concatenation or generated text representation is added.
Unknown, repeated or optional components, an empty key line and multiple
key lines report P401 at the offending source name.

For a new composite key, each component is a non-optional `Uuid`, `Int`,
`Str`, a nominal wrapper of one of those, or a closed enum with no payloads.
Preserve nominal identity when type-checking key values. Reject floats,
Dec, Bool, Posix, JSON, lists, records and payload-bearing unions as composite
components with P401. This restriction does not retroactively narrow the
existing single-key scalar types.

Enum components need explicit storage support in the implementation:
store the exact constructor name as text, constrain it to the declared
closed set, and decode it back to the same enum. The compiler generates the
CHECK set from the declaration; a migration adding a tag regenerates that
constraint. No arbitrary string is an enum value. Imported enums follow resolved names, not textual guesses.
Changing a key enum's storage names is a key-schema change. Numeric enum
ordinals and application string casts are not part of this amendment.

Illustrative syntax for the implementation:

```elm
type alias Membership =
    { group : Uuid, member : Uuid, role : Str }


table memberships : Membership
    key group member
    read fn user row = row.member == user.id
    insert fn user row = row.member == user.id
    update fn user row = row.member == user.id
    delete fn user row = row.member == user.id
```

Generate `PRIMARY KEY ("group", member)` as a table constraint, with checked,
quoted database column names in declared key order and non-null components.
The database arbitrates duplicates, including simultaneous inserts. One
member may belong to several groups and one group may have several members.
`Db.insertIfNew` retains its existing conflict/no-op contract; there is no
new replace/upsert behavior. No app-provided identity text enters a policy.

#### Full-key queries

Specify one pipeline step, `Db.byKey key table`, where `key` is a closed
record containing exactly the table's key fields with their declared types.
It returns a filtered table query, so existing terminals determine the result:

```elm
type alias MembershipKey =
    { group : Uuid, member : Uuid }


findMembership : MembershipKey -> Db.Query (Maybe Membership)
findMembership key =
    memberships |> Db.byKey key |> Db.first


changeRole key role =
    memberships |> Db.byKey key |> Db.update (fn row = { row | role = role })


removeMembership groupId memberId =
    memberships |> Db.byKey { group = groupId, member = memberId } |> Db.delete
```

The named record avoids tuple-order mistakes. Call-site record field order
has no effect. Missing/extra fields or wrong component types report P403;
using this step on a keyless table or after joins/grouping/projection reports
P402. Apply it only to a declared base table, at most once; subsequent normal
filters may further restrict the result. Single-key use takes `{ id = id }`;
existing filter pipelines continue unchanged. The full primary key matches
at most one row, so `Db.first` after `Db.byKey` returns exactly that permitted
row or `Nothing`; it does not choose between multiple matching rows.

Lower `byKey` to equality for **all** components joined by AND, in declared
key order, binding each value through a typed parameter slot. Additional
predicate and update slots follow the existing IR traversal rules. No value
is interpolated into SQL. A partial-key request uses `Db.filter` explicitly
and has ordinary multi-row semantics; `Db.first` on it still only takes the
first permitted row, not a unique-key guarantee.

Every component is immutable through `Db.update`, including an assignment
to the same value (P402, matching today's single-key rule). Preserve existing
operation grants, RLS and `Db.runAs!` behavior. Owning a key record grants no
extra access; in the example, querying another member's complete key still
returns no allowed row, and inserting for another member is refused by the
insert policy. These example policies belong to that application, not to
the composite-key feature.
For left-join absence checks, the first declared non-null key component
remains a sufficient presence witness; preserve optional-row decoding.

#### Schema metadata, IR and compatibility

Internally represent a key as an ordered list of column indices. Keep row
projection order separate. Record the ordered database names in a new
`postgres_keys` map in `capabilities.json`, for example
`"postgres_keys": { "memberships": ["group", "member"] }`. Emit entries for keyed
tables; a keyless table has no entry. Keep `postgres_schema`'s existing column
map. This is schema metadata, not a new database grant or capability.

A key-aware host validates each list against the schema (distinct, declared,
non-null, supported components), before listening, even for an unused table.
Use existing typed equality/AND IR for lookup predicates rather than a raw
SQL node. Take the next query-IR version (v2 if still free) for apps declaring
composite keys and require matching schema metadata for that version. Emit
all query sites of such an app at that version, and validate immutable-key
updates on the host as well as in the compiler. Existing v1 apps retain their
current behavior; absence of key metadata in an old v1 manifest is not proof
that an old table has no key.

Old hosts must not silently ignore the new schema contract. Raise the server
host floor (`oldest_host` in `src/punk/project_cli.zig`) to the first release
shipping the key-aware renderer/startup validator; test rejection of an old
prebuilt host even when the app has zero queries. Update native, Hermit,
compiler renderer and simulation wiring together. Unsupported versions and
invalid/missing metadata fail closed at startup with the existing P0502
path. Keep manifest drift checking (P504), parameter bounds and exact-IR cache
lookup. Update `docs/query-ir.md` with the implementation, not this ADR-only change.

#### Migrations and existing applications

New tables may start with a composite key. Store its full ordered list in
new schema snapshots; read old history's single-column marker as a singleton
list. Do not rewrite an old SQL version or archive. Generating/checking an
unchanged old schema remains a no-op, including after a compiler upgrade.

Preserve today's explicit migration path. Adding, removing, reordering or
replacing key components, changing a component's storage type, or converting
between a single and a composite key is a schema change. Without `migrate`
for the table it is refused as today (P405). With `migrate`, drop the old
`<table>_pkey` constraint and add `PRIMARY KEY (c1, c2, ...)` in declared
order. A rename preserving component identity through `old.x` stays a rename,
as today's `key_renamed` path handles; it does not replace the identity.

Existing rows must satisfy the new key. Duplicates or NULL components make
the database refuse `ADD PRIMARY KEY`, so the database migration version
fails transactionally as a whole; no rows are lost or merged. The author
supplies any required data transition rather than the compiler inventing
one. Preserve ADR0017's source archives, checksums, locked atomic publication
and newer-schema startup guard for these and ordinary non-key migrations.

Applications replacing a synthetic key supply an explicit migration with
valid data, or a new table with a validated copy and a deliberate switch.
Their data transition is outside this feature's acceptance. Syntax support
does not perform that transition or authorize data loss. No new blanket
key-change rejection or breaking restriction on existing single-key
migrations is introduced.

#### Mongo mapping and release gate

Choose a **compound unique index on the actual key fields**, in declaration
order, plus Mongo's generated `_id` as an internal storage identifier. Keep
fields at the top level; do not use an embedded `_id` document whose field
ordering becomes part of application identity. Never expose the generated
id as the declared table key. Use a non-sparse, non-partial unique index with
simple collation, plus required, non-null scalar field/enum validation.
Index creation and validation must finish successfully before serving; do
not suppress duplicate/index-conflict/validator errors or fall back to a
non-unique index. Preserve fixed scalar encoding, especially UUID values.
Existing raw collection APIs keep their separate semantics and grants.

This selects a future storage mapping, **not** permission to bypass the
separate Mongo table-policy ADR. The first implementation of this amendment
supports Postgres and rejects a table pipeline targeting Mongo with P402,
explaining that table policies/composite-key pipelines are not supported
there yet. It must not silently route to the unguarded collection API.
Full Mongo query parity, policy enforcement on every operation, immutable
keys, duplicate races and equivalent startup index verification wait for
that accepted security design. This follows #572's explicit option to defer
Mongo with a clear compiler diagnostic.

### Consequences and implementation acceptance

The API adds one table pipeline step rather than separate get/update/delete
families. Records keep names at call sites; existing filters remain useful
for partial keys. Composite identity removes the unsafe duplicated text id,
but adds schema/host version coordination and enum storage work. It does not
add joins on key records, foreign-key syntax, arbitrary unique constraints,
UUID casts in policies, Mongo policy enforcement or automatic rekeying.

Eelco accepted the amendment on 2026-12-30. Implementation remains future
work on #572 when Claude schedules it. The ADR PR is `Part of #572`, not its closure. Read
the final accepted text and current open-PR ownership before touching shared
compiler, CHANGELOG, reference or recipe files.

- [x] Claude reviewed the amendment and Eelco accepted it (2026-12-30).
- [ ] Compiler/golden tests cover ordered two/three-component keys, imported nominal/enum types, record field reordering, all P401/P402/P403 cases, immutable components and optional left-joined rows.
- [ ] Real Postgres tests cover full-key get/update/delete, independent groups/members, duplicate and concurrent insert, insertIfNew, and policies without idText (no cross-member insert/read/update/delete).
- [ ] Migration tests cover old history byte preservation and no-op regeneration; key changes refused without `migrate`, successful with it, and failing atomically on violating rows; identity-preserving renames, generated enum CHECK updates, unchanged non-key migrations and interrupted/conflicting publication.
- [ ] Renderer/startup tests reject malformed/repeated/missing metadata, undeclared/nullable components, old IR/host mismatches, and key updates; cover native, Hermit and simulation paths, including zero-query apps.
- [ ] Mongo target rejection is tested as P402 without broadening raw collection privileges; eventual parity remains gated on its separate policy ADR.
- [ ] Update actual API examples, llms.in.md/llms.txt, migration/endpoint recipes, query-IR specification and CHANGELOG only with implementation. Test the shipped compiler/reference and generated host versions together.

### Primary references

Checked 2026-12-30; these explain database guarantees, not shipped punk APIs:

- [PostgreSQL constraints](https://www.postgresql.org/docs/current/ddl-constraints.html): a primary key can span several non-null columns.
- [MongoDB compound unique index](https://www.mongodb.com/docs/manual/core/index-unique/create-compound/): uniqueness applies to the complete combination.
- [MongoDB unique indexes](https://www.mongodb.com/docs/manual/core/index-unique/): existing conflicting data prevents index creation; uniqueness alone does not make fields required.
