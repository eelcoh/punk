# ADR 0031: Host-Level OpenTelemetry (OTLP) Instrumentation

- **Status**: Accepted (2026-12-26)
- **Context**: [#331](https://github.com/eelcoh/punk/issues/331) (operability line after web, roadmap [#159](https://github.com/eelcoh/punk/issues/159)); followed by [#332](https://github.com/eelcoh/punk/issues/332) (business events) and [#333](https://github.com/eelcoh/punk/issues/333) (readiness and flags)
- **Related**: [ADR 0005](0005-outbound-http-capability.md) (outbound HTTP client and SSRF rules), [ADR 0006](0006-startup-arguments.md) (host configuration), [ADR 0009](0009-request-isolation.md) (request boundary and traps), [ADR 0010](0010-incoming-request-timeout.md) (request timeouts), [ADR 0023](0023-ambit-roc-platforms.md) (ambit as foundation), [ADR 0024](0024-query-ir-rendered-by-platform.md) (canonical query IR), [ADR 0026](0026-hermit-secret-channel.md) (Hermit secret channel), [ADR 0029](0029-project-model-and-name-resolution.md) (one project model from `punk.toml`), `docs/security.md` (T3, T4, T5)

## Context

In punk-lang, all side effects of a server application — incoming HTTP
requests, Postgres query IR execution, Mongo operations, outbound HTTP calls,
and secret checks — already cross the Rust platform host (`platforms/server/`).
Today the host logs through `tracing` (`platforms/server/host/src/lib.rs`,
`platforms/server/mongo/src/lib.rs`). The generated server entry points call
`ambit_server_native::init_tracing()` or `ambit_server_hermit::init_tracing()`,
which set the global subscriber via `tracing_subscriber::fmt().init()`. There
is no distributed tracing, no trace-to-log correlation, and no structured
metrics.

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
  `attack-surface.md`). `tracing-subscriber` (`0.3.23`) is already in the
  server lockfiles (`hermit`, `http`, `mongo`, `server`).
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
  Honeycomb, Datadog).
- *Cons*: punk maintains a few hundred lines of OTLP/HTTP JSON serialization
  and a bounded batch/metric aggregator instead of delegating them to
  `opentelemetry_sdk`. Wire-encoding bugs are easy to miss against a
  self-written receiver alone (in OTLP/JSON, trace and span IDs are hex
  strings, 64-bit integers and timestamps are decimal strings, and enums are
  numbers), so conformance must be tested against the official OpenTelemetry
  Collector in CI (see Decision §3 and Acceptance).

### Installing the `tracing` layer (ADR 0023)

Because `ambit_server_native::init_tracing()` and
`ambit_server_hermit::init_tracing()` call `tracing_subscriber::fmt().init()`,
they install a global subscriber — an OTLP layer cannot be attached afterwards.

- **A. The punk host builds its own subscriber when `otel` is on (chosen)**:
  when the `otel` feature is enabled, the generated server entry point does not
  call ambit's `init_tracing()`; instead it calls a helper in `punk-server` that
  installs `tracing_subscriber::registry().with(fmt_layer).with(otlp_layer)`.
  This adds `tracing-subscriber` as a direct (feature-gated) dependency of
  `punk-server` — it is already in the lockfiles — leaves ambit's API
  unchanged, and keeps today's `fmt` log format plus `trace_id`/`span_id`
  fields.
- **B. Add an additive `init_tracing_with(layer)` function in `ambit`**:
  rejected for now because it requires an ambit API change (ADR 0023). If
  ambit later adds such a hook, the host can switch without changing app
  config or behavior.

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

1. **Enabled via `punk.toml` (ADR 0029), instrumented through `tracing`.**
   - Enabling OTLP export is a `punk.toml` setting — never a hand-edited
     Cargo feature in `.punk/host/Cargo.toml`:

     ```toml
     [telemetry]
     otlp = true
     ```

   - When `[telemetry] otlp = true` is set, the compiler records
     `"telemetry": "otlp"` in `capabilities.json` (and `punk review` reports
     it as deployment-configured outbound telemetry egress, even though the
     destination URL is chosen at run time), and the generated server host
     enables the `otel` Cargo feature.
   - When `otel` is compiled in, the host installs its own
     `tracing_subscriber::registry()` combining the existing `fmt` format
     (extended with `trace_id`/`span_id` fields) and the OTLP layer, skipping
     ambit's `init_tracing()`. When `otel` is off, ambit's `init_tracing()`
     runs unchanged.
   - Add `tracing` spans directly at the host's boundaries:
     - Incoming HTTP request (`App::handle` in `platforms/server/host/src/lib.rs`)
     - Postgres query execution (`platforms/server/postgres`)
     - Mongo operations (`platforms/server/mongo`)
     - Outbound HTTP calls (`platforms/server/http`)
   - **No span per secret read or HMAC check.** Secret operations add noise
     with little value; instead, record a counter
     `punk.secret.verifications{outcome}` (and optionally a lightweight span
     event on the active request span) with no secret name or value.
   - Use standard OpenTelemetry semantic convention attribute names:
     - HTTP server: `http.request.method`, `http.route` (pattern/bounded label
       only, never raw path), `http.response.status_code`
     - Database: `db.system` (`postgresql` / `mongodb`), `db.operation.name`
       (e.g. `select`, `insert`, `update`, `delete`), `punk.query.id` (short
       deterministic hash of the canonical query IR shape from ADR 0024, with
       parameters as placeholders — never bound values or raw SQL text — stable
       across releases only as long as the IR format is unchanged; or a fixed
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
   - **`tracestate` and `baggage` are never read, stored, logged, or
     forwarded.** Baggage commonly carries user data, so dropping both avoids
     accidental leakage across boundaries.
   - Headers are excluded except for a fixed non-sensitive allowlist (e.g.
     `traceparent` validation outcome; never `Authorization`, `Cookie`, or
     custom secret headers).
   - Error attributes record error *categories/codes* (e.g. `trap`, `timeout`,
     `memory_limit`, Postgres SQLSTATE code), never raw exception text that
     could echo input data.

3. **In-house OTLP/HTTP JSON exporter, non-blocking request path, and v1
   sampling limit (T4).**
   - Implement Option B behind feature `otel`: serializes spans to
     `POST <endpoint>/v1/traces` and metrics to `POST <endpoint>/v1/metrics`
     as `Content-Type: application/json` following the OTLP/JSON specification
     (hex strings for trace/span IDs, decimal strings for 64-bit integers and
     timestamps, numeric enum values).
   - **Request path isolation:** when a span finishes, the request thread only
     performs a **non-blocking `try_send`** to a bounded channel (capacity
     2048 spans) drained by a single background exporter thread. Metric updates
     use lock-free atomics (or a brief non-I/O mutex for fixed-bucket
     histograms). No lock is ever held across network I/O, and request threads
     never wait on the exporter thread — a slow or unreachable collector cannot
     add latency to requests.
   - **Overflow and sampling:** v1 has **no sampler** (a known limit); under
     sustained load exceeding the 2048-span queue, excess spans are dropped on
     `try_send` and counted in `punk.telemetry.dropped_spans`. Adding a fixed
     ratio sampler (e.g. `OTEL_TRACES_SAMPLER=traceidratio`) is deferred until
     real load calls for it.
   - Each export request has a short wall-clock timeout and does not retry
     indefinitely. On graceful shutdown (`Draining`), the exporter performs one
     best-effort bounded flush.
   - **No-op when unset:** when `OTEL_EXPORTER_OTLP_ENDPOINT` is absent or
     empty, the OTLP layer is not installed and **no background thread or task
     is spawned**.

4. **Configuration, secret channel, TLS, and egress policy.**
   - Configuration comes exclusively from host environment/settings (never
     exposed to `.punk` code):
     - `OTEL_EXPORTER_OTLP_ENDPOINT`: base collector URL (unset = disabled
       no-op).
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
       operators sending telemetry to a sidecar/collector on a private or
       loopback network (metadata addresses remain unconditionally blocked,
       matching #241).
   - **TLS and SSRF enforcement:** the exporter validates
     `OTEL_EXPORTER_OTLP_ENDPOINT` at startup through the same URL, scheme,
     and IP-blocklist checks as `punk-server-http` (ADR 0005, #241).
     - **Public endpoints must use `https://`.** Plain `http://` is accepted
       **only** when the resolved address is loopback or private **and**
       `OTEL_ALLOW_PRIVATE_ENDPOINT=true` (sidecar collector), so API keys in
       `OTEL_EXPORTER_OTLP_HEADERS` never travel in clear text over a public
       network.
     - Cloud metadata ranges (`169.254.0.0/16`, `fe80::/10`, IPv4-mapped /
       NAT64 equivalents, `10.0.2.100`) are always refused.
     - Redirects are refused.
     - Invalid URLs, disallowed `http://`, or blocked endpoints fail startup
       cleanly (fail closed) rather than silently dropping telemetry or
       bypassing checks.
   - **Relationship to `capabilities.json` / Landlock (K6):**
     - `capabilities.json` records `"telemetry": "otlp"` at build time when
       `[telemetry] otlp = true` is set in `punk.toml`, making the egress
       visible in `punk review` without granting arbitrary `[capabilities.http]`
       access to `.punk` code.
     - On Linux, `Lockdown` adds a Landlock `Grant::Connect` only for the
       single resolved host port of `OTEL_EXPORTER_OTLP_ENDPOINT` when it is
       set at startup (and zero extra ports when unset).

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
     the active request/child span only when OTel is active (never injecting
     `tracestate` or `baggage`).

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
       - `punk.secret.verifications{outcome}` (no secret name or value)
       - `punk.telemetry.dropped_spans` (bounded queue overflow)
     - Cardinality is bounded: `http.route` is never the raw path (grouped as
       `UNMATCHED` until a static route label is available).
     - Runtime memory metrics are emitted only on targets where the platform
       can report them cleanly (omitted on Hermit where unavailable rather than
       reporting misleading zeros).

## Consequences

### Positive

- Every server app with `[telemetry] otlp = true` gets correlated traces,
  trace-aware logs, and RED + trap/timeout metrics with zero `.punk` code and
  zero extra tokens for agents.
- Reusing `punk-server-http`'s `rustls` + SSRF-hardened client keeps the crate
  count, binary size, vendored offline cache, `cackle.toml` ACLs, and
  `attack-surface.md` minimal, leaves ambit's API unchanged, and keeps Hermit
  cross-compilation simple.
- Privacy and availability invariants (T3, T4) are enforced at the host
  boundary, and real OTLP/JSON conformance is proved against the official
  OpenTelemetry Collector in CI.
- Unset endpoint preserves today's behavior with no background task and no
  extra Landlock ports.

### Negative / Trade-offs

- punk owns a small OTLP/HTTP JSON encoder, W3C `traceparent` parser, and
  bounded batch/metric aggregator instead of reusing `opentelemetry_sdk`.
- No sampler in v1: under burst load exceeding the 2048-span queue, spans are
  dropped rather than sampled deterministically.
- `punk.query.id` is stable across releases only as long as the canonical query
  IR format (ADR 0024) stays unchanged.
- Until a static route-label mechanism exists (e.g. from #224), `http.route`
  is `UNMATCHED` rather than `/notes/{id}` — safe against PII leakage and
  cardinality explosion, at the cost of coarser per-route metrics initially.
- Apps enabling `[telemetry] otlp = true` without `[capabilities.http]` will
  pull in `rustls`, `rustls-pki-types`, and `webpki-roots` (the same TLS stack
  `punk-server-http` already uses) plus direct `tracing-subscriber` usage in
  `punk-server` (already present in the server lockfiles).

### Decisions (Eelco, 2026-12-26)

1. **Exporter choice**: Option B — the small in-house OTLP/HTTP JSON exporter
   on `punk-server-http`, verified against the official OpenTelemetry Collector
   in CI.
2. **Subscriber installation (ADR 0023)**: `punk-server` builds its own
   `tracing_subscriber::registry()` when `otel` is on. No `ambit` API change.
3. **Default in `punk new server`**: opt-in — `punk new server` does **not**
   write `[telemetry] otlp = true`.
4. **Loopback/private collector flag**: `OTEL_ALLOW_PRIVATE_ENDPOINT` as
   proposed (`false` by default). Plain `http://` is accepted only for a
   private or loopback address with the flag set, and metadata addresses are
   always blocked.
5. **Follow-up for `http.route` patterns**: `http.route` stays `UNMATCHED` in
   #331, and real patterns come with #224.

## Acceptance criteria for #331 implementation

- [x] This ADR is accepted by Eelco.
- [x] `[telemetry] otlp = true` in `punk.toml` writes `"telemetry": "otlp"` to
      `capabilities.json` (surfaced in `punk review`) and turns on the `otel`
      feature in the generated host.
- [x] With `OTEL_EXPORTER_OTLP_ENDPOINT` set, a request running a Postgres
      query produces a correlated trace (request span + query child span) in a
      tiny CI OTLP/HTTP JSON receiver.
- [x] **Real-collector conformance job in CI:** sends traces and metrics from a
      running server to the official OpenTelemetry Collector (pinned container
      image, `debug` exporter) and verifies that spans, metrics, IDs, 64-bit
      ints, timestamps, enums, and expected attributes arrive cleanly.
- [x] Tests prove that no query parameter values, bodies, secrets,
      `OTEL_EXPORTER_OTLP_HEADERS`, `tracestate`, `baggage`, or raw request
      paths appear in spans, attributes, logs, or metrics, and that no span is
      opened per secret read/verification (only `punk.secret.verifications`).
- [x] Tests cover strict `traceparent` validation (malformed/oversized/zero IDs
      ignored) and both `link` (default) and `continue` modes.
- [x] Tests cover bounded-queue overflow (non-blocking `try_send`, drops spans,
      increments `punk.telemetry.dropped_spans`, never blocks requests), plain
      `http://` rejection on public endpoints, and SSRF blocking (metadata
      always blocked; private blocked unless opted in).
- [ ] Unset endpoint spawns no exporter task and shows no measurable overhead
      (before/after benchmark).
- [x] Builds and exports on `x86_64-unknown-hermit` (the `hermit` CI job sends
      a span to the test receiver, with `OTEL_EXPORTER_OTLP_HEADERS` passing
      through the ADR 0026 secret channel).
- [x] `docs/security.md` (new egress, T3, T4), `platforms/server/README.md`,
      tutorial docs, and `[package.metadata.ambit]` / `attack-surface.md`
      reports are updated.

### Implementation evidence

The accepted decision above is unchanged. The checklist records delivered
implementation and verification. Claude accepted the same-revision performance
control in [#331](https://github.com/eelcoh/punk/issues/331#issuecomment-8207830195)
and requested informative active-export and individual median/p99 measurements.

- Project opt-in, reviewed capability output, generated feature selection,
  host-only settings and the native/Hermit secret channel are covered by
  `test/telemetry-startup.py`, `test/hermit-telemetry.sh` and host startup tests.
- [Generated Collector acceptance](../../platforms/server/host/telemetry-acceptance.md)
  documents native/Hermit request and query correlation, fixed labels, privacy,
  RED metrics and shutdown. `test/telemetry-collector.sh` also exercises the
  pinned official Collector's protocol/metrics/overflow/negative cases.
- Host ingress and telemetry protocol tests cover strict parents, both modes,
  probes, trap categories and no-ID disabled paths. Transport tests cover
  private/public/metadata destinations, TLS and credential redaction.
- [Verification](../../platforms/server/host/telemetry-verification.md) and
  [pool checkout](../../platforms/server/host/telemetry-pools.md) evidence cover
  the remaining counters and backend durations without secret or connection
  labels. Pool metrics landed in [#643](https://github.com/eelcoh/punk/pull/643),
  whose full CI included actual ACL checks and all four generated native/Hermit
  Collector context-mode checks.
- [The benchmark](../../bench/telemetry-noop/README.md) records real generated
  native handlers, raw paired timings, feature selection and no-exporter/ID/
  leak assertions. The recorded run found no slowdown in its two workloads.
  It is a same-revision compiled-out control, not a historical build or proof
  of zero overhead for every host boundary. The
  [performance guide](../../platforms/server/host/telemetry-performance.md)
  records all three modes, individual median/p99, the paired interval and
  active receive/drop totals. The measurements are delivered; the criterion
  stays open for final review of this evidence, including the small clock
  p99 difference and limits on universal overhead claims.
- [Security](../security.md), the
  [server guide](../../platforms/server/README.md),
  [settings tutorial](../tutorial/src/settings.md#host-telemetry) and
  [endpoint recipe](../../skills/punk-endpoint/SKILL.md) explain the declaration,
  settings, privacy, egress and deployment rules. The committed ambit reports
  were regenerated with the production host changes; this measurement-only
  harness adds no production crate, API or OS grant.
