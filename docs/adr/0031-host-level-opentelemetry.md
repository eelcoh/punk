# ADR 0031: Host-Level OpenTelemetry (OTLP) Instrumentation

- **Status**: Proposed
- **Context**: [#331](https://github.com/eelcoh/punk/issues/331) (operability line after web, roadmap [#159](https://github.com/eelcoh/punk/issues/159)); followed by [#332](https://github.com/eelcoh/punk/issues/332) (business events) and [#333](https://github.com/eelcoh/punk/issues/333) (readiness and flags)
- **Related**: [ADR 0005](0005-outbound-http-capability.md) (outbound HTTP client and SSRF rules), [ADR 0006](0006-startup-arguments.md) (host configuration), [ADR 0009](0009-request-isolation.md) (request boundary and traps), [ADR 0010](0010-incoming-request-timeout.md) (request timeouts), [ADR 0024](0024-query-ir-rendered-by-platform.md) (canonical query IR), [ADR 0026](0026-hermit-secret-channel.md) (Hermit secret channel), `docs/security.md` (T3, T4, T5)

## Context

In punk-lang, all side effects of a server application — incoming HTTP
requests, Postgres query IR execution, Mongo operations, outbound HTTP calls,
and secret reads — already cross the Rust platform host (`platforms/server/`).
Today the host logs through `tracing` (`platforms/server/host/src/lib.rs`,
`platforms/server/mongo/src/lib.rs`, initialized by `ambit_server_native` or
`ambit_server_hermit`), with no distributed tracing, no trace-to-log
correlation, and no structured metrics.

For an agent-authored language, putting telemetry plumbing inside `.punk`
application code would waste tokens, clutter domain logic, and let handlers
accidentally omit spans or leak sensitive values. Instrumentation belongs at
the host boundary, where it applies uniformly with zero `.punk` code and can
enforce punk's privacy and availability invariants (`docs/security.md` T3, T4)
by construction.

Constraints from the repository today:

- `platforms/server/host` (`punk-server`) keeps a minimal dependency list
  (`ambit-*`, `hmac`, `sha2`, `tracing`) and is checked by `cargo ambit check`
  (fmt, clippy, `cackle.toml` via `cargo acl`, and committed
  `attack-surface.md`).
- `platforms/server/http` (`punk-server-http`) already provides a minimal,
  SSRF-hardened HTTP/HTTPS client using `rustls` (`ring`, `std`, `tls12`,
  `logging`), `rustls-pki-types`, `webpki-roots`, and `tracing`, targeting both
  `x86_64-unknown-linux-gnu` and `x86_64-unknown-hermit`.
- Offline builds vendor host crates (`tools/release/vendor-hosts.sh`), and
  every server app must build cleanly for both Linux containers and Hermit
  unikernels (QEMU/Firecracker).
- `ambit`'s core API must not change; there is no `.punk` telemetry API; CLI
  and TUI platforms are out of scope; nothing changes in `roc-lang/roc`.

## Options considered

### Exporter stack

#### A. `opentelemetry` + `opentelemetry-otlp` (HTTP/protobuf + rustls)

Add the upstream `opentelemetry`, `opentelemetry_sdk`, `opentelemetry-otlp`,
and `tracing-opentelemetry` crates with HTTP/protobuf transport (avoiding
gRPC/`tonic` for Hermit compatibility).

- *Pros*: standard SDK covering batching, sampling, OTLP protobuf encoding,
  and metrics aggregation; familiar to Rust operators.
- *Cons*: pulls in a large transitive dependency graph (dozens of crates
  including `prost`, async/runtime glue, and HTTP client plumbing unless
  heavily customized), increases compile time, binary size, and vendored
  offline cache size, requires reviewing and maintaining broader `cackle.toml`
  ACLs and `attack-surface.md` diffs, and risks subtle cross-compilation
  issues on `x86_64-unknown-hermit`.

#### B. Small in-house OTLP/HTTP JSON exporter on `punk-server-http` (chosen)

Write a compact `tracing` layer behind a Cargo feature (`otel`) that encodes
spans, correlated log context, and periodic RED/host metrics directly as
standard OTLP/HTTP JSON (`POST /v1/traces`, `POST /v1/metrics`) and sends them
through `punk-server-http`'s existing `rustls` + SSRF-hardened transport.

- *Pros*: zero new external crates for apps that already link
  `punk-server-http` (and minimal reuse — `rustls`/`webpki-roots` only — when
  an app enables `otel` without `[capabilities.http]`); reuses the exact
  SSRF, redirect-refusal, TLS, and timeout enforcement of ADR 0005; easy to
  audit in `cackle.toml` and `attack-surface.md`; trivial to cross-compile for
  `x86_64-unknown-hermit`; small binary footprint; JSON payloads are accepted
  by every standard OTLP collector (OTel Collector, Grafana Alloy, Jaeger,
  Honeycomb, Datadog) and trivially asserted by a tiny test receiver in CI.
- *Cons*: punk maintains a few hundred lines of OTLP/HTTP JSON serialization
  and a bounded batch/metric aggregator instead of delegating them to
  `opentelemetry_sdk`; protobuf wire encoding is omitted (JSON is slightly
  larger on the wire, acceptable for bounded batches of spans and pre-aggregated
  metrics).

### Incoming `traceparent` handling

- **Always continue external traces**: lets an unauthenticated client inject
  arbitrary `trace-id` values or attach its requests to another caller's trace
  if the server is directly exposed.
- **Always ignore `traceparent`**: loses distributed trace correlation even
  behind a trusted gateway or reverse proxy.
- **Strict validation + new root with span link by default, opt-in continue
  (chosen)**: validate every incoming `traceparent` strictly (W3C version `00`,
  exact 55-byte length, lowercase hex, non-zero `trace-id` and `span-id`). By
  default (`OTEL_TRACEPARENT_MODE=link`), start a fresh server trace and attach
  the validated remote context as a span link so untrusted callers cannot forge
  or stitch parent trace IDs. Behind a trusted proxy/mesh, deployments can set
  `OTEL_TRACEPARENT_MODE=continue` to inherit the remote `trace-id` and
  `parent_span_id`.

### How the host obtains `http.route`

In punk, route matching lives in `.punk` code, so `App::handle` receives only
the raw request path.

- **Use the raw path**: rejected — raw paths carry user IDs, tokens, and email
  addresses, violating T3 and exploding metric cardinality (T4).
- **Drop `http.route` completely**: safe, but makes RED metrics per route
  impossible.
- **Emit a fixed sentinel (`UNMATCHED`) by default, plus optional static route
  label set by host-visible dispatch when available (chosen)**: the initial
  implementation never records raw request paths; `http.route` is recorded only
  when matched against a bounded static route label (for example, provided by a
  future compiler/dispatch metadata table from #224 or a bounded allowlist),
  otherwise `http.route` is omitted on spans and grouped under `UNMATCHED` in
  metrics. This keeps #331 independent of #224 and requires no `.punk` API.

## Decision

1. **Instrument through existing `tracing`, gated by Cargo feature `otel`.**
   - Add `tracing` spans directly at the host's existing boundaries:
     - Incoming HTTP request (`App::handle` in `platforms/server/host/src/lib.rs`)
     - Postgres query execution (`platforms/server/postgres`)
     - Mongo operations (`platforms/server/mongo`)
     - Outbound HTTP calls (`platforms/server/http`)
     - Secret reads/verifications (timing and outcome only, never names/values
       beyond the configured operation)
   - Place the OTLP exporter in a Cargo feature `otel` (reusing
     `punk-server-http`'s TLS/HTTP client stack). The boundary instrumentation
     code is identical whether `otel` is compiled in or not.
   - Use standard OpenTelemetry semantic convention attribute names:
     - HTTP server: `http.request.method`, `http.route` (pattern/bounded label
       only, never raw path), `http.response.status_code`
     - Database: `db.system` (`postgresql` / `mongodb`), `db.operation.name`
       (e.g. `select`, `insert`, `update`, `delete`), `punk.query.id` (short
       deterministic hash of the canonical query IR from ADR 0024, or a fixed
       operation label for Mongo)
     - HTTP client: `http.request.method`, `server.address`, `server.port`,
       `http.response.status_code` (no full URL path/query string if it may
       carry tokens)
     - Correlated logs: attach `trace_id` and `span_id` fields from the active
       request span to `tracing` log events emitted during that request (both
       host events and sanitized `Log.*` calls).

2. **Privacy by construction (`docs/security.md` T3).**
   - Raw request paths, query strings, parameter values, request/response
     bodies, raw SQL text, and `Secret` values are **never** attached to spans,
     span events, or metric labels.
   - Headers are excluded except for a fixed non-sensitive allowlist (e.g.
     `traceparent` validation outcome; never `Authorization`, `Cookie`, or
     custom secret headers).
   - Error attributes record error *categories/codes* (e.g. `trap`, `timeout`,
     `memory_limit`, Postgres SQLSTATE code), never raw exception text that
     could echo input data.

3. **In-house OTLP/HTTP JSON exporter with bounded, non-blocking buffering.**
   - Implement Option B behind feature `otel`: serializes spans to
     `POST <endpoint>/v1/traces` and metrics to `POST <endpoint>/v1/metrics`
     as `Content-Type: application/json` using the OTLP JSON schema.
   - Buffers spans in a fixed-capacity ring/channel (e.g. 2048 spans, flushed
     by a single background thread every few seconds or when a batch fills).
   - On overflow, new spans are **dropped** and a host counter
     (`punk.telemetry.dropped_spans`) is incremented — export never blocks a
     request handler and never grows memory without bound (`docs/security.md`
     T4).
   - Each export request has a short wall-clock timeout and does not retry
     indefinitely. On graceful shutdown (`Draining`), the exporter performs one
     best-effort bounded flush.
   - No-op when unset: when `OTEL_EXPORTER_OTLP_ENDPOINT` is absent or empty,
     the exporter is not installed and **no background thread or task is
     spawned**.

4. **Configuration, secret channel, and egress policy.**
   - Configuration comes exclusively from host environment/settings (never
     exposed to `.punk` code):
     - `OTEL_EXPORTER_OTLP_ENDPOINT`: base HTTPS/HTTP collector URL (unset =
       disabled no-op).
     - `OTEL_SERVICE_NAME`: defaults to the app name from `punk.toml`.
     - `OTEL_EXPORTER_OTLP_HEADERS`: comma-separated `key=value` headers for
       collector authentication. Treated as a **secret**: added to
       `FORBIDDEN_ENV_KEYS` in `platforms/server/host/src/hermit_secrets.rs`
       so on Hermit it travels strictly via the ADR 0026 startup secret fetch
       (`PUNK_SECRETS_URL`), never on the kernel command line (`-append`). On
       Linux it is read from the process environment at startup and redacted
       from all logs/diagnostics.
     - `OTEL_TRACEPARENT_MODE`: `link` (default) or `continue`.
     - `OTEL_ALLOW_PRIVATE_ENDPOINT`: `false` (default) or `true`, for
       operators sending telemetry to a sidecar/collector on a private/loopback
       network (metadata addresses remain unconditionally blocked, matching
       #241).
   - **SSRF and outbound policy**: the exporter validates
     `OTEL_EXPORTER_OTLP_ENDPOINT` at startup through the same URL, scheme,
     and IP-blocklist checks as `punk-server-http` (ADR 0005, #241).
     - Cloud metadata ranges (`169.254.0.0/16`, `fe80::/10`, IPv4-mapped /
       NAT64 equivalents, `10.0.2.100`) are always refused.
     - Private/loopback destinations are refused unless the operator sets
       `OTEL_ALLOW_PRIVATE_ENDPOINT=true`.
     - Redirects are refused.
   - **Relationship to `capabilities.json` / Landlock (K6)**: because OTel is a
     deployment-time operator choice (not app-requested egress), it does not
     require granting an app-code `[capabilities.http]` entry that `.punk`
     code could abuse. Instead:
     - `capabilities.json` records a boolean host-level flag (or nothing if
       unset), never granting arbitrary outbound HTTP to app code.
     - On Linux, `Lockdown` adds a Landlock `Grant::Connect` only for the
       single resolved host port of `OTEL_EXPORTER_OTLP_ENDPOINT` when it is
       set at startup (and zero extra ports when unset).
     - Invalid URLs or blocked endpoints fail startup cleanly (fail closed)
       rather than silently dropping telemetry or bypassing SSRF checks.

5. **Incoming `traceparent` validation.**
   - Parse strictly according to W3C Trace Context Level 1: version `00`,
     length 55 bytes, lowercase hex digits, non-zero `trace-id` and
     `parent-id`, valid 2-hex-digit `trace-flags`. Any invalid or oversized
     header is ignored without error and counted as invalid.
   - `OTEL_TRACEPARENT_MODE=link` (default) creates a new trace ID and attaches
     the validated remote context as a span link.
   - `OTEL_TRACEPARENT_MODE=continue` inherits the remote `trace-id` and
     `parent_span_id` and records `parent_is_remote: true`.
   - Outbound `HttpClient` calls inject a fresh `traceparent` header reflecting
     the active request/child span only when OTel is active.

6. **Metrics.**
   - Exported periodically via `POST <endpoint>/v1/metrics` using bounded
     in-memory counters and fixed-bucket latency histograms:
     - RED per `(http.request.method, http.route, http.response.status_code)`:
       request count, error count (5xx), duration histogram (ms).
     - Punk-specific host signals:
       - `punk.request.traps` (500 from overflow/trap/crash, ADR 0009)
       - `punk.request.timeouts` (504, ADR 0010)
       - `punk.request.memory_limit_hits` (`request-memory` exceeded)
       - `punk.db.pool_wait_ms` (Postgres/Mongo pool wait duration)
       - `punk.telemetry.dropped_spans` (bounded queue overflow)
     - Cardinality is bounded: `http.route` is never the raw path (grouped as
       `UNMATCHED` until a static route label is available).
     - Runtime memory metrics are emitted only on targets where the platform
       can report them cleanly (omitted on Hermit where unavailable rather than
       reporting misleading zeros).

## Consequences

### Positive

- Every server app gets correlated traces, trace-aware logs, and RED + trap/
  timeout metrics with zero `.punk` code and zero extra tokens for agents.
- Reusing `punk-server-http`'s `rustls` + SSRF-hardened client keeps the crate
  count, binary size, vendored offline cache, `cackle.toml` ACLs, and
  `attack-surface.md` minimal and keeps Hermit cross-compilation simple.
- Privacy and availability invariants (T3, T4) are enforced at the host
  boundary and testable directly against a tiny OTLP/HTTP JSON receiver in CI.
- Unset endpoint preserves today's behavior with no background task and no
  extra Landlock ports.

### Negative / Trade-offs

- punk owns a small OTLP/HTTP JSON encoder, W3C `traceparent` parser, and
  bounded batch/metric aggregator instead of reusing `opentelemetry_sdk`.
- Until a static route-label mechanism exists (e.g. from #224), `http.route`
  is `UNMATCHED` rather than `/notes/{id}` — safe against PII leakage and
  cardinality explosion, at the cost of coarser per-route metrics initially.
- Apps enabling feature `otel` without `[capabilities.http]` will pull in
  `rustls`, `rustls-pki-types`, and `webpki-roots` (the same TLS stack
  `punk-server-http` already uses).

### Open questions for Eelco

1. **Exporter choice**: confirm Option B (small in-house OTLP/HTTP JSON
   exporter on `punk-server-http`) over Option A (`opentelemetry` +
   `opentelemetry-otlp`).
2. **Default `OTEL_TRACEPARENT_MODE`**: confirm `link` (new root trace with
   span link, untrusted-safe default) vs `continue`.
3. **Feature default in `punk new server`**: should `otel` be enabled by
   default in the scaffolded `Cargo.toml` (still a runtime no-op when
   `OTEL_EXPORTER_OTLP_ENDPOINT` is unset) or opt-in?
4. **Loopback/private collector flag**: confirm `OTEL_ALLOW_PRIVATE_ENDPOINT`
   (default `false`, metadata always blocked) for sidecar collectors in
   Kubernetes/Compose.
5. **Follow-up for `http.route` patterns**: confirm keeping `http.route`
   bounded/`UNMATCHED` in #331 and attaching real patterns once #224 (endpoints
   as data) or a compiler route hint lands.

## Acceptance criteria for #331 implementation

- [ ] This ADR is accepted by Eelco.
- [ ] With `OTEL_EXPORTER_OTLP_ENDPOINT` set, a request running a Postgres
      query produces a correlated trace (request span + query child span) in a
      tiny CI OTLP/HTTP JSON receiver.
- [ ] Tests prove that no query parameter values, bodies, secrets,
      `OTEL_EXPORTER_OTLP_HEADERS`, or raw request paths appear in spans,
      attributes, logs, or metrics.
- [ ] Tests cover strict `traceparent` validation (malformed/oversized/zero IDs
      ignored) and both `link` and `continue` modes.
- [ ] Tests cover bounded-queue overflow (drops spans, increments
      `punk.telemetry.dropped_spans`, never blocks requests) and SSRF blocking
      (metadata always blocked; private blocked unless opted in).
- [ ] Unset endpoint spawns no exporter task and shows no measurable overhead
      (before/after benchmark).
- [ ] Builds and exports on `x86_64-unknown-hermit` (the `hermit` CI job sends
      a span to the test receiver, with `OTEL_EXPORTER_OTLP_HEADERS` passing
      through the ADR 0026 secret channel).
- [ ] `docs/security.md` (new egress, T3, T4), `platforms/server/README.md`,
      tutorial docs, and `[package.metadata.ambit]` / `attack-surface.md`
      reports are updated.
