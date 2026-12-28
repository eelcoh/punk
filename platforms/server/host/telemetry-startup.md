# punk-lang telemetry startup settings

`punk_server::telemetry_config` implements host-only startup parsing for
[ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md). It adds no
`.punk` API or dependency and does not enable telemetry by itself. The project
opt-in, subscriber installation and generated-host wiring remain within
[#331](https://github.com/eelcoh/punk/issues/331).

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
the secret callback. Future host wiring must retain the disabled recorder and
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

Tests cover short-circuiting disabled configuration, defaults and explicit
modes, malformed/bounded/non-UTF-8 values, error privacy, and the actual Hermit
secret-bundle fetch feeding headers into configuration. Existing loader tests
iterate the forbidden keys to prove header rejection on `-append`. Run them
with `cargo test --locked --manifest-path platforms/server/host/Cargo.toml`.

This library slice changes no generated host, so there is no `oldest_host`
bump. It does not expose a working `[telemetry]` deployment option yet. The
opt-in flag/feature, subscriber startup helper, host instrumentation, shutdown
flush, no-op measurements and running-app Collector/Hermit export still follow.
