# punk-lang server telemetry protocol

This crate implements the protocol foundation of [#331](https://github.com/eelcoh/punk/issues/331)
under accepted [ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md):
trace context selection, bounded cumulative metric aggregation and OTLP/HTTP
JSON encoding.

It uses `no_std` with `alloc`, has no external dependencies and forbids unsafe
code. It performs no I/O, reads no environment variables and creates no
threads. The [HTTP adapter](../http/README.md) authorizes startup endpoints
and transports exports from the [bounded worker](../telemetry-runtime/README.md).
The host supplies fresh random IDs, timestamps and trusted startup
metadata. `TraceParent::parse` is the only incoming-header parser: it accepts
exactly the version-00 format selected by the ADR, discards unknown flag bits,
and rejects malformed or zero IDs without retaining input.

`Context::request` defaults to a fresh local trace with a link to a valid
remote context. Continue mode adopts the remote trace ID and parent span;
the host still supplies the new span ID and recording decision. A child
keeps the trace, gets a fresh span ID and has a local parent. `header()` emits
only `traceparent`; no API accepts `tracestate` or baggage.

Span names, attribute keys, HTTP methods, database operations and error
categories are fixed. Query identity is an eight-byte hash supplied by the
canonical query-shape instrumentation, encoded as hex; the caller must never
hash bound values. Server spans omit `http.route` until static route metadata
exists (#224). Hostnames accept bounded host/IP characters, excluding URLs,
paths, credentials and controls; actual endpoint authorization, DNS/SSRF
checks and TLS belong to the transport. Service names are bounded, trusted
startup settings and JSON-escaped. Client response status is optional: network
errors and nonstandard codes omit it rather than inventing a response.
There are no setters for arbitrary
attributes, raw SQL, error messages, paths, bodies, secrets or header maps.

An encoding call accepts up to 2048 spans and returns at most 2 MiB of JSON.
It uses hex IDs, quoted decimal 64-bit integers/timestamps, numeric enums and
the OTLP remote-parent/link flags. The relevant standards are the
[OTLP JSON mapping](https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding),
[trace message schema](https://github.com/open-telemetry/opentelemetry-proto/blob/main/opentelemetry/proto/trace/v1/trace.proto)
and [W3C Trace Context](https://www.w3.org/TR/trace-context/).

## Metrics

`metrics::Metrics` records completed requests, host failures, database pool
waits, secret verification outcomes, dropped spans and invalid traceparents.
The host supplies non-negative `Duration` values and Unix nanoseconds. There
is no route setter: exact RED series use only the fixed HTTP method enum,
validated status code and `http.route=UNMATCHED`. Secret counters accept only
`accepted` or `rejected`, without a name or value. No memory gauges are emitted
when the runtime cannot supply them.

Each request contributes to `punk.http.requests`, `punk.http.errors` (5xx
only) and `punk.http.duration_ms`. Histograms use inclusive upper bounds
`[1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000]` milliseconds and
one final bucket above 10 seconds. `punk.db.pool_wait_ms` uses the same buckets,
with only `postgresql` and `mongodb` as database labels. Host counters are
`punk.request.traps`, `punk.request.timeouts`, `punk.request.memory_limit_hits`,
`punk.secret.verifications`, `punk.telemetry.dropped_spans` and
`punk.telemetry.invalid_traceparents`.

The aggregator reserves space for 256 exact method/status combinations at
construction; recording does not allocate. Additional combinations use one
preallocated series with only `otel.metric.overflow=true`, following the
[OpenTelemetry overflow rule](https://opentelemetry.io/docs/specs/otel/metrics/sdk/#overflow-attribute).
Previously seen combinations keep their exact series; overflow preserves
request/error/histogram totals without retaining new labels. The maximum is
257 RED series, two pool histograms, two verification outcomes and five
unlabelled host counters. Lookup and histogram updates have fixed upper bounds.

`encode_metrics` serializes an immutable cumulative snapshot as
`ExportMetricsServiceRequest`, for `POST /v1/metrics`. Collection never resets
the counters, so a failed export does not lose its interval. The host must
serialize updates with a brief non-I/O mutex, copy into a preallocated snapshot
using `clone_from`, then release the mutex before encoding or network I/O; this pure crate installs no locks
or exporter. Keep snapshot end timestamps non-decreasing and the start
constant for the process lifetime. Counts saturate at `i64::MAX` because
OTLP sum `asInt` is signed. A saturated histogram stops accepting whole
observations, preserving `count == sum(bucketCounts)`; it never wraps.

The [metric message schema](https://github.com/open-telemetry/opentelemetry-proto/blob/main/opentelemetry/proto/metrics/v1/metrics.proto)
requires quoted 64-bit counts/timestamps, numeric cumulative temporality
(`2`), monotonic sums, numeric histogram sums/bounds and non-cumulative bucket
counts. Metric payloads use the same 2 MiB limit as traces. No exemplar or
arbitrary label API exists.

## Validation

From this directory:

```sh
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
cargo ambit check
```

From the repository root, with Docker (or `PUNK_CONTAINER_ENGINE=podman`):

```sh
sh test/telemetry-collector.sh
```

The conformance test builds a deterministic Rust fixture, sends its linked
server trace, Postgres child and continued remote trace to the pinned
official OpenTelemetry Collector, and verifies its decoded debug output.
It also sends cumulative RED/host metrics and a cardinality-overflow snapshot,
checks decoded counts, durations, outcome labels and integer precision, verifies
JSON wire types and requires the Collector to reject a malformed ID and an
out-of-range signed metric. The container uses an allocated loopback port by
default;
`PUNK_TELEMETRY_TEST_PORT` and `PUNK_TELEMETRY_TEST_CONTAINER` can select
isolated test resources. The test removes only its own container and files.
Normal host CI runs the unit and Collector tests; the ambit stage checks
the crate's ACL and attack-surface report.

## Remaining #331 work

The production host does not link this crate yet. This slice exposes no new
`punk.toml` setting or `.punk` API and changes no generated host, so it needs
no `oldest_host` bump. The bounded worker/queue and snapshot scheduling live in
[`telemetry-runtime`](../telemetry-runtime/README.md). Production host wiring,
subscriber/log correlation, configuration/egress,
host-boundary instrumentation, no-op measurements and Hermit end-to-end export
remain implementation steps on #331. The real-Collector test here
proves trace and metric wire compatibility and worker/HTTP transport export;
full acceptance additionally
requires traces and metrics from a running punk server.
