# Query IR for Postgres

This specification implements stage 1 of [ADR 0024](adr/0024-query-ir-rendered-by-platform.md).
It describes the checked operations in a table pipeline. The original SQL
emitter remains the reference during the parity stage.

## Boundary

The compiler resolves the pipeline, verifies its columns and types, and
checks the table's policies before it emits a query. It records the
declared schema and all emitted queries in `capabilities.json`. The
Postgres host validates the queries against that schema and renders them
before serving requests.

Query operands derived from program values are typed parameter slots.
Their values travel through the existing parameter list. The IR carries
neither program values nor SQL fragments supplied by the app. The host
constructs SQL from a closed set of operations and quotes identifiers
after checking them against the declared schema. Raw `Sql.query` text
continues through the existing guarded path. Row-level security policies
remain in `schema.sql`.

## Version 1 model

A query has a version and an operation. Read queries identify their
source table, joins, predicates, grouping, ordering, offset, limit,
and projection. Each join introduces a numbered source. A column
reference consists of a source number and a column name. A left join
makes the joined row optional. The compiler keeps the projection order
used by the row decoder.

Insert queries carry an ordered list of columns and parameter slots.
Update queries carry ordered assignments and their predicates. Delete
queries carry their predicates. The renderer uses the operation to select
the statement form and validates the affected columns and parameters
before writing SQL.

Expression forms cover declared column references, numbered parameters,
the checked unary and binary operations, null tests, and grouped
aggregates. Operator and aggregate names denote fixed variants selected
by the compiler. A parameter slot has a one-based index and the column
type inferred by the query checker. The host validates the slots and
uses their indices to render PostgreSQL placeholders.

## Parity and execution

For each query in the golden cases, examples, and benchmark apps, CI
compares the Postgres render with the existing compiler SQL byte for
byte. The parity corpus also exercises the query representation in
the real database and simulation test hosts. Invalid versions, unknown
operations, undeclared identifiers, and inconsistent parameter slots
fail startup with a diagnostic. Parser and renderer fuzzing exercise
malformed inputs without connecting to a database.
