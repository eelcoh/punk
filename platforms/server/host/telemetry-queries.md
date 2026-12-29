# punk-lang Postgres query telemetry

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
database execution, including a pool wait inside the adapter. Separate pool-wait
metrics are not implemented here.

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
unset endpoint. Its small receiver tests the host integration; official
Collector acceptance remains part of #331.

Transaction start/commit have no separate spans yet; a commit failure appears
only on the request span. Mongo/outbound child boundaries and propagation,
secret-verification counters, pool-wait metrics and the no-op benchmark remain
separate #331 work. No `.punk` API, generated host wiring or ambit API is changed
by this slice.
