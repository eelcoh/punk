# punk-lang database pool checkout metrics

With the project's existing telemetry opt-in and a configured deployment
endpoint, the host records `punk.db.pool_wait_ms` as a cumulative fixed-bucket
histogram in milliseconds. Its only attribute is `db.system`, with the two
fixed values `postgresql` and `mongodb`. No pool identity, address, connection
string, database/collection name, query, parameter, connection ID or error text
enters the metric. Pool activity creates no spans or request IDs.

The duration is **checkout duration**, including waiting for a free connection
and establishing a connection when needed. It excludes execution of the query
after checkout. Postgres measures each `Pool::take` attempt, including a failed
or expired-deadline attempt. Queries inside an already-open transaction do not
check out again. Mongo uses the official driver's completed CMAP checkout
success/failure durations; server selection, commands and unrelated CMAP
events are not samples. A driver cancellation without a completed checkout
event cannot supply a duration and is not fabricated as a zero sample.

These are backend-wide measurements, so startup work, host readiness checks
and trusted Rust batch operations can contribute checkouts. Probes still
produce no request spans or RED samples. Zero observations for an unused
backend remain distinct from fabricated checkout samples.

Current generated hosts install the authorized typed subscriber before
constructing the database backend. Each backend captures an optional metrics
handle once. It contains no request context and can move to driver threads;
it never owns the exporter or delays shutdown. Backends constructed before
subscriber installation keep a disabled handle; construct a new backend after
installation to enable recording. There is no new global recorder, application API, ambit
hook, hosted symbol or generated-wiring change.

Without the `otel` feature, or with an unset endpoint, Postgres reads no extra
telemetry clock and performs no telemetry allocation or aggregation. Mongo
installs no event handler. Enabled recording uses the existing brief non-I/O
aggregator lock, with no formatting, export I/O or new asynchronous work in
the checkout path. Existing connection limits, deadlines, TLS, grants and
query results are unchanged.

Tests cover typed-subscriber capture, disabled handles, recording on another
thread without request context or exporter ownership, fixed labels, actual
Postgres contention and a deadline failure, exclusion of transactional query
execution, Mongo success/failure event mapping, and real generated native
Postgres/Mongo exports with privacy and disabled-export checks.
