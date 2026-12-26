# Query IR for Postgres

This specification implements stage 1 of [ADR 0024](adr/0024-query-ir-rendered-by-platform.md).
It describes the checked operations in a table pipeline. The original SQL
emitter remains the reference during the parity stage.

## Boundary

The compiler resolves the pipeline, verifies its columns and types, and
checks the table's policies before it emits a query. It records the
declared schema and all emitted queries in `capabilities.json`. The
Postgres host validates the queries against that schema and renders them
before serving requests. The `postgres_schema` field maps unquoted SQL
table names to maps of unquoted SQL column names. These names are the
compiler's lower snake-case SQL names before keyword quoting. The host
compares them exactly and performs no further case-folding. Column entries contain
a storage `type` (`str`, `int`, `float`, `bool`, `posix`, `uuid`, `dec`,
or `json`) and a `nullable` boolean. The compiler omits the field when
there are no declared Postgres tables.

At each query site with an IR encoding the compiler embeds the same
canonical IR string as in the startup list. The host indexes the rendered
queries by content hash and confirms exact IR equality on lookup. An
absent entry is an internal error. The request path never parses or
renders an unlisted query.

Query operands derived from program values are typed parameter slots.
Their values travel through the existing parameter list. The IR carries
neither program values nor SQL fragments supplied by the app. The host
constructs SQL from a closed set of operations and quotes identifiers
after checking them against the declared schema. Raw `Sql.query` text
continues through the existing guarded path. Row-level security policies
remain in `schema.sql`.

## Version 1 model

A query has a version and an operation. The v1 host rejects unsupported
versions during startup and identifies the received and supported
versions in its diagnostic. Read queries identify their
source table, joins, predicates, grouping, ordering, offset, limit,
and projection. Each join introduces a numbered source. A column
reference consists of a source number and a column name. A left join
makes the joined row optional. The compiler keeps the projection order
used by the row decoder.

For direct reads, the compiler collects an object with `version: 1`,
`operation: "select"`, the resolved `table` SQL name, ordered
`columns` SQL names and a Boolean `first`. When true, `first` represents
the implicit `LIMIT 1` of `Db.first`. The basic form
collects reads with no pipeline steps and carries no program literals.
The compiler gathers these objects from the app and its imported program
modules. The project collection deduplicates exact IR strings and retains
the order of first discovery.

A direct column projection adds `projection` after `first` and before
any filter. Its nonempty array lists each declared source `column` and
output `alias`, in that key order and in row-decoder order. It covers both
scalar and record projections. A whole-row read omits `projection`.

A single equality filter of a non-nullable column against a parameter
adds `equal` after `first`. Its keys are `column`, `slot`, and `type`, in
that order. The parameter occupies slot 1 and has the declared storage
type. The compiler emits this form when the existing expression lowers
to an uncast equality. Pagination slots follow the equality parameter
when present.

A read with a single sort by a declared column appends an `order` key
after `first`. Its object contains the unquoted SQL `column` name and a
Boolean `descending`, in that order. Unsorted reads omit `order`. The
renderer validates the column against the table and applies the same
identifier quoting as for projection columns.

With two or more column sorts, the read uses `orders` in the same position
in place of `order`. The array contains the same column and direction
objects in SQL priority order, so the last pipeline sort appears first.
An encoding contains at most one of `order` and `orders`.

An all-rows read with `Db.take` appends `limit` after `order` when a
sort is present, or after `first` otherwise. Its value is the one-based
index of the existing integer parameter, after any equality parameter.
The renderer emits `LIMIT GREATEST($n::bigint, 0)` after any ordering.
The argument itself remains in the parameter list.

A supported read with `Db.drop` appends `offset` as its last key. The
offset references the next integer parameter after any equality or explicit
limit and renders as `OFFSET GREATEST($n::bigint, 0)`. SQL places the
explicit limit before the offset, and the implicit
`Db.first` limit after the offset, matching the compiler's clause order.

A direct filter may also use `comparison` in the same position as `equal`.
It adds an `operator` field after the parameter type. The accepted variants
are `ne`, `lt`, `le`, `gt`, and `ge`. Each compares a column with a parameter of the same type. A nullable
column supports equality and inequality, rendered as `IS NOT DISTINCT FROM`
and `IS DISTINCT FROM` from the manifest schema. The two filter keys are
mutually exclusive.

A direct `Nothing` test uses `null_test` in the same position, with the
declared nullable `column` and a boolean `negated` flag. It consumes no
parameter and renders as `IS NULL` or `IS NOT NULL`.

A typed expression predicate uses `predicate` with `expression` followed
by `grouped`. The expression must produce a non-nullable boolean.
`grouped` records parentheses around an `OR` at the root of one filter
in a pipeline with multiple filters.

When all predicates in a pipeline of two or more filters are supported,
`filters` replaces the single predicate key. The array contains one object
per filter in pipeline order. Each object contains its single predicate
key and value. The renderer joins them with `AND` and checks parameter
slots across the sequence.

An unfiltered `Db.delete` or one with a supported parameter equality uses
`operation: "delete"` and `first: false`. It carries the same table and
columns fields. The optional `equal` field follows `first`. Projection,
ordering, limits, and offsets are invalid for this operation. The renderer
produces `DELETE FROM` followed by the table and optional predicate.

The manifest stores the collected objects as canonical JSON strings in
`postgres_query_ir`. Using strings preserves the bytes after the outer
JSON is decoded. The compiler omits the field when no encodings were
collected. At startup the Postgres capability validates and renders the
entire list, including in deployments that manage grants separately.
An invalid entry stops startup with `P0502` and identifies its index in
`postgres_query_ir`. Simulation setup checks the list before creating
its database and gives the rendered queries to the test host. Requests
look up rendered SQL by the exact canonical IR and reuse the database's
prepared-statement cache. An unlisted IR fails with `P0502`. Regenerate
`capabilities.json` with `punk check --schema` when a query changes.
Compilation reports `P504` if an emitted IR is absent from the app's manifest.

The compiler still emits reference SQL for parity checks and `Db.toSql`.
Queries whose shape has no IR encoding still use compiler SQL during this
stage.

Canonical direct-read JSON is compact UTF-8 with the keys in this order:
`version`, `operation`, `table`, `columns`, `first`. Every key is present,
including `first` when false. Sorted reads append `order`. There is no
whitespace outside strings, no byte order mark, and no trailing newline.
Escape double quotes and
backslashes, and use the JSON short escapes for backspace, form feed,
newline, carriage return, and tab. Encode the remaining U+0000–U+001F
characters as `\u00xx` with lowercase hex digits. Emit all other characters
as UTF-8, including forward slashes. The hash and equality check both use
these exact bytes.

Insert queries use `operation: "insert"` followed by the table, its ordered
columns, the matching one-based `slots` array, and `ignore_conflict`.
The renderer requires one consecutive slot for each declared column and
adds `ON CONFLICT DO NOTHING` when `ignore_conflict` is true.
Direct updates use `operation: "update"` with `first: false` and ordered
`assignments` listing the columns assigned to consecutive parameters. An
expression update replaces `assignments` with `set_expressions`, an
ordered array of objects with `column` and `value`. Each value must match
its column type. The renderer validates the assignment expressions in
order before consuming the predicate slots. Delete queries carry their
predicates.

An expression is an object with one tag. `column` names a declared
column, `parameter` carries `slot`, `type`, and `nullable`, and `boolean`
selects the fixed SQL keyword `TRUE` or `FALSE`. A `binary` node carries
`op`, `left`, and `right`. A `unary` node carries `op` and `operand`.
`is_null` carries `operand` and `negated` and requires a nullable
expression. The renderer checks consecutive slots, operand types, and
operator precedence before generating SQL.

A compiled query expression can nest up to 14 nodes on any branch. Each
node can take two levels of JSON, leaving room for the four enclosing
levels of a query. Parentheses are transparent. A value computed outside
the query takes one parameter node. `punk check` reports P402 when an
expression exceeds the limit.

Reads with joins, grouping, or a computed projection or sort key use
`plan` after `first` and before any pagination slots. The plan contains `projection`, `joins`, `filters`, an
optional `group_by` expression, `having`, and `orders`, in that order.
Outputs carry `alias` and `expression`. An empty projection represents
one empty record per selected row. [PostgreSQL SELECT](https://www.postgresql.org/docs/current/sql-select.html)
Joins carry `table`, a `left`
flag, and a boolean `on` expression. Each join sees its own table and
the preceding sources. A reference in a join uses `source_column` with
a zero-based `source` index and a declared `column`; the renderer names
the sources `t0`, `t1`, and so on. A left-joined source becomes nullable
after its own join condition.

`group_key` references the compiled key, `count` renders `COUNT(*)`, and
`aggregate` names a fixed operation (`sum`, `min`, `max`, or `avg`) and
its typed `operand`. Aggregate results use the same fixed casts as the
legacy compiler SQL. Slot numbering visits the group key once, then
projection, join conditions, filters, having predicates, orders, and
pagination. Group-key references reuse the key's SQL and slots.

Expression forms cover declared column references, numbered parameters,
the checked unary and binary operations, null tests, and grouped
aggregates. Operator and aggregate names denote fixed variants selected
by the compiler. A parameter slot has a one-based index and the column
type inferred by the query checker. The host validates the slots and
uses their indices to render PostgreSQL placeholders. The renderer
selects any required conversions from fixed rules for the slot type and
expression context. The IR provides no cast text. The current ordinary
slot renders as `$n`. Casts used in RLS policy generation, including
`::uuid`, `::numeric`, and `::jsonb` for session settings, remain in
`schema.sql`. The parity renderer also preserves fixed casts used in
query expression lowering, such as aggregate result conversions.

| Form | Accepted variants |
| --- | --- |
| Comparison | Equal, not equal, less than, less than or equal, greater than, greater than or equal |
| Boolean | And, or, not, true, false |
| Arithmetic | Add, subtract, multiply, unary negation |
| Text | Concatenation |
| Null tests | Is null, is not null |
| Aggregates | Count rows, sum, min, max, average |
| Joins | Inner join, left join |
| Ordering | Ascending, descending. PostgreSQL provides the default null ordering for each direction. |

Type checks apply within each form. The host rejects unknown variants.
The renderer keeps the existing order of sort keys, which gives the last
pipeline sort first priority.

## Parity and execution

The renderer belongs to the Postgres capability crate in `ambit-roc`.
The `punk-render-query` helper exposes the same renderer for the golden
checks and `punk review --queries src/Main.punk`. It reads a capabilities manifest from stdin
and writes one tab-separated pair per query in manifest order. Each pair
contains the canonical IR string and the rendered SQL. If validation fails,
the helper exits with an error before writing any pairs.

During the parity stage, CI compares the Postgres render byte for byte
against compiler SQL at every covered query site in the golden cases,
examples, and benchmark apps. A pipeline left on compiler SQL fails the
check with its source file and line. Raw `Sql.query` calls use their existing
path outside this report. Keep the direct-read fixture with the `user`
column in this corpus to verify that the renderer quotes the PostgreSQL
keyword as `"user"`.
The benchmark references also run through `punk test` with a real Postgres
in CI. Invalid versions, unknown
operations, undeclared identifiers, and inconsistent parameter slots
fail startup with a diagnostic. Parser and renderer fuzzing exercise
malformed inputs without connecting to a database.
