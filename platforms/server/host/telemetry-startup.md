# punk-lang telemetry startup settings

`punk_server::telemetry_config` implements host-only startup parsing for
[ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md). It adds no
`.punk` API or dependency and does not enable telemetry by itself. The project
opt-in now selects generated-host wiring through `[telemetry] otlp = true`.
Postgres query child spans include a fixed operation and `punk.query.id`, never
SQL or values; see [query telemetry](telemetry-queries.md).
Mongo children use fixed operation labels without collection/document data.
[Outbound children](telemetry-outbound.md) propagate a fresh host-owned context.

The host supplies separate callbacks for non-secret settings and authentication
headers. On native systems startup may read the standard environment variables;
on Hermit, settings come from the startup settings fetch and headers must
come from the fetched `HermitSecrets` bundle, never an environment fallback.
`OTEL_EXPORTER_OTLP_HEADERS` is in the loader's `FORBIDDEN_ENV_KEYS`: presence on
the kernel command line fails startup before fetching, with no supplied value
in the error. The parser reads no environment variables or files, performs no
network operations, starts no worker and adds nothing to application `Settings`.
The host-only setting names must remain separate from the app's `SETTINGS` list.

| Setting | Default and validation |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Missing/empty disables telemetry. Otherwise an ASCII HTTP(S) URL of at most 2048 bytes, without credentials, whitespace, query, fragment or backslash. |
| `OTEL_SERVICE_NAME` | Missing/empty uses the application name; 1–256 UTF-8 bytes, matching the protocol's startup service-name bounds. |
| `OTEL_TRACEPARENT_MODE` | `link` by default; only `link` and `continue` are accepted. |
| `OTEL_ALLOW_PRIVATE_ENDPOINT` | `false` by default; only `true` and `false` are accepted. |
| `OTEL_EXPORTER_OTLP_HEADERS` | Secret source only, absent means no authentication. At most 8192 ASCII bytes without controls; final header syntax is checked by the transport. |

A missing/empty endpoint returns before reading any other setting or invoking
the secret callback. Generated wiring retains the disabled recorder and
skip IDs, resolution, transport construction and exporter startup in that case.
Invalid UTF-8 and invalid supplied options fail with fixed error categories
that name the setting but never its value. Config has no Debug/Display or raw
header/endpoint getters. Its `authorize` callback passes those two sensitive
inputs directly to the transport constructor, along with the private opt-in.

Parsing validates shape and bounds only. Startup must call the
[`OtlpTransport`](../http/README.md) constructor and propagate its authorization
failure: check every resolved IP, refuse metadata/redirects, require HTTPS for
public destinations and explicit opt-in for private/loopback destinations, and
pin the accepted addresses. No egress grant or successful configuration parse
substitutes for those checks. Service metadata and traceparent mode remain
separate typed outputs for subscriber setup.

## Feature-gated subscriber and lifetime

The optional `otel` Cargo feature exposes `punk_server::telemetry`. The
transport remains a generic callback, so the core host does not depend on its
own HTTP adapter or read endpoint/auth settings itself. Call `prepare` with
the parsed config and the app's `SETTINGS` before loading app settings. It
rejects every host setting name, including the separately fetched header
secret, in that application list. An absent config skips the constructor and
creates no recorder, clock or worker state. Constructor failures become a
fixed authorization category without retaining foreign error text.

Use `Prepared::inspect_transport` to obtain authorized metadata, such as the
collector port, for startup egress grants. It invokes no callback for an absent
endpoint, so no extra grant is needed. No raw config getter or HTTP/lockdown
dependency is introduced. `Prepared::install_subscriber` builds the exact
Registry/INFO/typed-export/fmt stack from the tracing helper and installs it as
the global subscriber without starting an exporter. `Installed::start` follows
application of the collector grant through the existing main-thread lockdown.
`Prepared::install` remains a convenience for already-locked-down hosts.
It preserves the existing `log`-to-`tracing` bridge as well as native tracing events. Skip ambit's
`init_tracing` when using this helper. A global-subscriber conflict drops the
prepared transport synchronously without a worker or network call. If worker
creation fails, startup fails with a fixed category; it must not publish the
application. Hermit selects `ansi = false`.

Generated native hosts call `install_subscriber_with_format` with the parsed
`LOG_FORMAT` and terminal/`NO_COLOR` state. It writes plain or JSON events to
stdout before startup and Lockdown warnings. Without OTel, the generated
`logging` feature installs the same formatter with no typed exporter dependency.
`LOG_FORMAT` remains a host setting, separate from application `SETTINGS`.

The returned `Runtime` owns shutdown; its telemetry/recorder handles do not.
Keep it alive until accepting stops and handlers drain, then call `shutdown`
from the existing shutdown callback for one bounded best-effort flush. An unset
endpoint installs the fmt logger with a disabled recorder and no worker. The
runtime exporter also exposes a prepared state for this ordering; its existing
one-step `start` keeps its previous behavior. No additional signal handler is
installed.

The library's default dependency graph remains unchanged. Generated hosts
select `logging`; `otel` additionally selects typed export. Optional
subscriber packages are the same already reviewed fmt stack used by the tracing
helper and ambit's logger. Default host tests compile the helper through dev
dependencies so the existing ACL job exercises its real installed layer stack.
The host and telemetry crates gain no environment, filesystem, network or process
grants. Only `tracing-subscriber` receives the existing fmt logger's `env` grant
because its constructor reads `NO_COLOR` before the explicit ANSI override.
The generated native host's Linux lockdown grant permits any address on the
collector's port; the exporter pins connections to the authorized collector
address, so the process sandbox alone does not enforce that destination.

Tests exercise disabled preparation, all reserved settings, redacted foreign
errors, actual global subscriber installation, typed-span export and log
correlation, refusal before worker creation when another subscriber is already
installed, and shutdown. An exporter test verifies synchronous transport drop
before start and buffering followed by explicit start/flush.

Tests cover short-circuiting disabled configuration, defaults and explicit
modes, malformed/bounded/non-UTF-8 values, error privacy, and the actual Hermit
secret-bundle fetch feeding headers into configuration. Existing loader tests
iterate the forbidden keys to prove header rejection on `-append`. Run them
with `cargo test --locked --manifest-path platforms/server/host/Cargo.toml`.

Generated hosts require v0.1.13 or newer. The project commands, container
builds and unikernel script select the feature from the declared manifest.
All five host names are refused in app `SETTINGS` even with the feature off.
A declared opt-in without the feature fails the build or startup closed; a compiled feature
without a declaration does not enable export.

`Owner` transfers the runtime from startup to the post-drain callback. It
atomically binds the app handles and stores runtime ownership; shutdown during
startup rejects a later `start` without creating a worker. Dropping one clone
does not stop other owners; dropping the final owner retains the runtime's
bounded fallback shutdown. `shutdown` consumes the runtime once and releases
the ownership mutex
before the bounded network flush. Native installs logging before migrations;
Hermit installs it after the startup bundle arrives and before migrations.
The native regression boots a real generated host, exercises missing/invalid
endpoints, checks probe/privacy/log/RED behavior, and bounds a silent collector.
The generated Hermit regression boots that real app with credentials from the
one-shot secret channel and flushes on serial shutdown. The
[disabled telemetry benchmark](../../../bench/telemetry-noop/README.md)
records separate generated native handler measurements and their limits.

The pinned microVM guest now also exposes `Draining::stop_on_shutdown_line_then`:
its callback runs after the bounded handler drain and before process exit, with
an independent two-second flush / ten-second total exit deadline. The real
Hermit/Collector regression drives this hook with the owner, including a silent
collector. Generated application wiring puts `Owner::shutdown` in this callback
because `process::exit` skips destructors.

## Incoming host requests

With the `otel` feature, `App::with_telemetry(&runtime)` attaches the installed
runtime's recorder/subscriber handles to the application. It does not own the
runtime or its shutdown, install another subscriber, create a worker, authorize
a collector or add egress. Keep the runtime until handler drain as above.
A disabled runtime keeps `Ingress` empty: a request performs no traceparent
lookup, ID generation, telemetry allocation or telemetry clock read. Without
the feature, the ingress field and instrumentation are compiled out entirely.

Application requests reaching `App::handle` get a host-stack scope before
entering Roc's owned request stack. The configured liveness and readiness
paths contribute neither spans nor RED metrics, so routine probes do not
dominate quiet services; they also skip telemetry header lookup and ID generation.
Body-limit rejections and ordinary app replies finish with their actual status.
The outer startup/draining wrappers can still answer before calling `App`;
those responses are outside this boundary. Final Roc trap categories are
`trap`, `timeout` and `memory_limit`; an ordinary 500 is not counted as a Roc
trap. The scope restores logging context after completion, and an abandoned
host scope records a fixed 500/other instead of a successful partial result.
All exported route metrics use `UNMATCHED`; raw paths, queries, bodies, header
values, trap messages and secrets are never telemetry attributes.

Only `traceparent` is inspected. Exactly one valid 55-byte version-00 header
can supply a link (default) or continued remote parent; duplicates, invalid
bytes and oversized values are ignored and counted once per request.
`tracestate` and `baggage` are not consulted or forwarded by ingress telemetry.
Fresh nonzero trace/span IDs come from the application's existing trusted host
Random provider. Four attempts bound a broken all-zero provider; in that case
traces are omitted but response metrics still work. V1 records every request,
independently of the untrusted incoming sampling bit. Extension methods share
`_OTHER`, and nonstandard statuses outside the protocol's 100–599 range are
normalized to fixed 500/other in telemetry without changing the response.

Default host tests exercise the production scope through its existing dev
stack, including real `App` probes/body rejection, privacy, context modes,
malformed/duplicate parents, fresh IDs, bounded bad entropy and fixed error
categories. Generated hosts select this API through the project opt-in and
startup/scaffold wiring described above. Postgres queries create child spans
under the active request, and Mongo calls create children with fixed operation
labels. [Outbound HTTP children](telemetry-outbound.md) propagate a fresh
`traceparent` from the active context. [Hosted HMAC verification](telemetry-verification.md)
counts only accepted/rejected outcomes, without secret spans, names or values;
pure comparisons, signing and reads are excluded. [Pool checkout metrics](telemetry-pools.md)
record acquisition durations with a fixed backend label. These boundaries
require no `.punk` telemetry API.
