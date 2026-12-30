# punk-lang database query telemetry

With the project's existing telemetry opt-in and an active deployment endpoint,
`roc_pg_run` creates a typed child boundary under the nearest active request
boundary. This covers both `Database::run_as` and queries in an open
`Transaction`. The existing hosted guard prevents a Roc trap from jumping over
Rust resources while a query is running. The child closes and restores the
request context before that guard exits; it owns no exporter or shutdown state.

The span contains only `db.system = postgresql`, a fixed `db.operation.name`,
and an optional `punk.query.id`. For canonical IR already present in the
database's rendered manifest, that ID is the first eight bytes of SHA-256 of
the exact canonical IR bytes, encoded as sixteen lowercase hex digits. It is
a diagnostic shape identifier, not a security identifier; it changes when the
canonical IR format changes. Bound values, user/transaction settings, rendered
SQL and database error messages never enter the metadata constructor. Legacy
raw SQL and unlisted IR use `other` without a query ID; query authorization and
the existing missing-IR failure remain unchanged.

Database errors use the fixed `database` category. SQLSTATE `57014` (query
cancellation), or an elapsed incoming deadline, uses `timeout`. Successful
queries have no error category. The boundary includes manifest resolution and
database execution, including a pool wait inside the adapter. Separate
[pool checkout metrics](telemetry-pools.md) measure acquisition at the backend.

With no endpoint, the optional ingress state returns before query lookup,
hashing, JSON parsing, allocation, random ID generation or clocks. The whole
call is compiled out with `otel` off. Calls outside a typed request create no
standalone query trace. Zero IDs and a reused parent ID are rejected with at
most four random draws; telemetry failure never prevents the query itself.

Unit tests exercise the actual hosted call with a database and transaction,
shape identity across different parameter values, parent/context restoration,
fixed failures, raw/unlisted queries, disabled behavior and broken entropy.
Linking those real ABI calls also links the existing missing-request `abort`
guard in `app`; the ACL permits `terminate` for the host's test binary only.
Production permissions are unchanged.
`test/telemetry-queries.py`, run by the scaffold CI stage, boots an unmodified
generated Postgres host with a fresh database and role. It verifies successful
insert/list/find queries, a revoked-permission failure, request/child IDs and
time ranges, stable shape IDs, payload privacy, and no export/worker with an
unset endpoint. Its small receiver tests the host integration; the
[official Collector acceptance](telemetry-acceptance.md) additionally checks
generated native and Hermit hosts.

## Mongo operations

`roc_mongo_run` uses the same bounded child-scope lifecycle for ordinary and
transactional calls. Metadata takes only the numeric operation tag: it cannot
receive collection names, filter/sort fields, documents, stages or values.
It emits `db.system = mongodb` and a fixed operation, with no `punk.query.id`.

| Hosted tag | Operation |
| --- | --- |
| 1 (find) | `select` |
| 2 (count), 8 (aggregation count) | `count` |
| 3 (insert), 4 (insert if new) | `insert` |
| 5 | `update` |
| 6 | `delete` |
| 7 | `aggregate` |
| unknown | `other` |

Code `50` or an elapsed incoming deadline uses `timeout`; other errors use
`database`. An insert-if-new duplicate (`11000`) is a successful no-op and
therefore has no error category. Collection validation still runs first;
invalid collection names are rejected before reaching the capability call.
No authorization, conversion, transaction or duplicate-handling rule changes.

Tests exercise all eight real hosted calls both normally and in a transaction,
parent restoration, duplicate/error classification and the disabled path.
`test/telemetry-mongo.py` boots a generated Mongo host with a unique database,
checks a real transaction and duplicate failure, verifies span correlation and
privacy, deletes its test documents, and confirms no export/worker without an
endpoint. It uses the existing replica-set test service and the scaffold stage.

Transaction start/commit have no separate spans yet; a commit failure appears
only on the request span. [Secret-verification counters](telemetry-verification.md)
and [pool checkout metrics](telemetry-pools.md) have separate host boundaries.
The [disabled telemetry benchmark](../../../bench/telemetry-noop/README.md)
measures plain and clock handlers, without database operations. No `.punk`
telemetry API or ambit API is added.

The [generated Collector acceptance](telemetry-acceptance.md) additionally checks
real native and Hermit request/query workloads after the official Collector
decodes them, including both context modes, failures, RED and privacy.
