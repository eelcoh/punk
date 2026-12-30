# Outbound HTTP telemetry

punk-lang instruments `HttpClient.send!` and `sendWithHeaders!` at the hosted
call, inside the existing Roc hosted guard. Applications need no telemetry
code. The installed host runtime and an active typed request context are
required; startup, probes and calls outside a request create no client roots.
An absent endpoint returns before telemetry URL/manifest parsing, allocation,
ID generation and clock reads. The exporter transport is a separate path and
cannot recursively instrument itself.

The host matches the parsed URL's origin against `capabilities.json` before
creating telemetry metadata. Only the canonical host/port from that reviewed
allowlist and a fixed method label can enter the client span. Missing manifests,
malformed URLs and unlisted origins create no child or propagated context.
This check grants no access: the existing HTTP client still enforces its own
allowlist, per-setting secret origins, TLS, SSRF policy, redirects and deadlines.
The current hand-written outbound capability wiring described in the server
README is unchanged; enabling telemetry alone grants no app HTTP capability.

Each child inherits the active trace ID and receives a fresh nonzero span ID
from the host Random capability. Four attempts bound zero/reused-parent entropy;
a broken provider omits the child and propagation without blocking the call.
The peer receives exactly one `traceparent` identifying this child. The scope
finishes and restores its parent before leaving the hosted guard. Ingress
link/continue policy therefore also governs the outgoing trace.

Response codes in 100–599 are exported as `http.response.status_code`;
4xx/5xx are fixed `other` failures. A missing response or a nonstandard code
exports no invented status, and never changes the app's original result.
Transport/deadline errors map only to `network`, `timeout` or `other`.
Raw error codes/messages, URL paths/queries/fragments, request/response bodies,
headers, setting names and credentials never enter OTLP.

Distributed context headers are reserved at this host boundary, including
when telemetry is disabled: case-insensitive plain `traceparent`, `tracestate`
and `baggage` fields are removed without reading/copying their values; secret
fields with those names fail with fixed `invalid_request` before credential
resolution. This prevents caller or app context from overriding the host's
context and prevents secret values from masquerading as propagation headers.
Other request fields and ordinary secret headers retain their existing handling.

Tests exercise both actual hosted entry points, fixed failure categories,
context restoration, duplicate/mixed-case headers, credential privacy, broken
entropy and no-op paths. `test/telemetry-outbound.py` builds a generated native
host with the existing documented HTTP capability wiring and an isolated
loopback peer (private-IP opt-in and its one exact connect-port grant only for
that test, including the listener workers). It compares the peer's
header with the exported child, checks parent/time containment and response
statuses, and repeats with no endpoint to prove no propagation/export. The
[official Collector acceptance](telemetry-acceptance.md) separately covers
generated request/query workloads. The
[disabled telemetry benchmark](../../../bench/telemetry-noop/README.md)
measures plain and clock handlers; it does not measure outbound I/O performance.
