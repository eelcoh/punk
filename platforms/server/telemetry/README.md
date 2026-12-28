# punk-lang server telemetry protocol

This crate implements the first part of [#331](https://github.com/eelcoh/punk/issues/331)
under accepted [ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md):
trace context selection and bounded OTLP/HTTP JSON trace encoding.

It uses `no_std` with `alloc`, has no external dependencies and forbids unsafe
code. It performs no I/O, reads no environment variables and creates no
threads. The host supplies fresh random IDs, timestamps and trusted startup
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
startup settings and JSON-escaped. There are no setters for arbitrary
attributes, raw SQL, error messages, paths, bodies, secrets or header maps.

An encoding call accepts up to 2048 spans and returns at most 2 MiB of JSON.
It uses hex IDs, quoted decimal 64-bit integers/timestamps, numeric enums and
the OTLP remote-parent/link flags. The relevant standards are the
[OTLP JSON mapping](https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding),
[trace message schema](https://github.com/open-telemetry/opentelemetry-proto/blob/main/opentelemetry/proto/trace/v1/trace.proto)
and [W3C Trace Context](https://www.w3.org/TR/trace-context/).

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
It also verifies the JSON wire types and requires the Collector to reject a
malformed ID. The container uses an allocated loopback port by default;
`PUNK_TELEMETRY_TEST_PORT` and `PUNK_TELEMETRY_TEST_CONTAINER` can select
isolated test resources. The test removes only its own container and files.
Normal host CI runs the unit and Collector tests; the ambit stage checks
the crate's ACL and attack-surface report.

## Remaining #331 work

The production host does not link this crate yet. This slice exposes no new
`punk.toml` setting or `.punk` API and changes no generated host, so it needs
no `oldest_host` bump. Metrics encoding/aggregation, the bounded queue,
subscriber/log correlation, authorized transport, configuration/egress,
host-boundary instrumentation, no-op measurements and Hermit end-to-end
export remain implementation steps on #331. The real-Collector test here
proves trace wire compatibility; full acceptance additionally requires
traces and metrics from a running punk server.
