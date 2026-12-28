# punk-lang outbound HTTP and telemetry transport

`Client` implements the server's capability-gated outbound HTTP/HTTPS client
under [ADR 0005](../../../docs/adr/0005-outbound-http-capability.md). The optional
`otel` feature exposes `telemetry::OtlpTransport`, the network adapter for the
[bounded exporter worker](../telemetry-runtime/README.md) under
[ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md).

## Startup authorization

The host supplies the endpoint, authentication header setting and private
endpoint opt-in to `OtlpTransport::new` before applying process lockdown. This
crate reads no environment variables or secret files. The host must keep its
disabled recorder when the endpoint is absent or empty; constructing a transport
with an empty endpoint is an error.

The constructor reuses the client's URL parsing, bounded DNS lookup and SSRF
checks. It accepts at most 16 resolved addresses and checks **every address**.
Public destinations require HTTPS. HTTP is allowed only for private/loopback
destinations with explicit opt-in. Private HTTPS also requires opt-in. Metadata,
link-local and QEMU metadata addresses remain blocked, including mapped/NAT64
forms; opting in does not permit multicast, reserved or other special ranges.
Redirects are never followed. TLS uses the existing rustls roots and validates
the original hostname while connecting to an authorized IP.

Accepted IPs are pinned until restart. Export does no further DNS lookup, so
DNS changes cannot redirect an authorized transport to a new address. Operators
must restart after a collector's address changes. Startup resolution has a
2-second wait limit; an OS resolver call that outlives it may leave its one
helper finishing in the background. No resolver runs on a request/export path.
Native `Grants` returns only `Connect(endpoint_port)`, without a DNS grant. The
bounded `server_address()` label comes from the parsed, authorized origin.

The endpoint is limited to 2048 bytes and cannot contain credentials, query
parameters, fragments, controls or backslashes. An optional base path is
preserved and followed by `/v1/traces` or `/v1/metrics`. Authentication headers
use comma-separated `key=value` pairs with percent decoding; `+` stays literal.
Limits are 8 KiB total, 32 pairs, 128 bytes per name and 4096 per value. Duplicate
names, controls, framing/reserved headers, `traceparent`, baggage and tracestate
are rejected. Tokens and endpoint paths have no public accessor or Debug/Display
representation. Configuration errors are fixed categories without input values.

## Export behavior

Each POST carries bounded OTLP/JSON from the protocol crate. One absolute
deadline covers connect, TLS, write and read, capped at 2 seconds and shortened
by the worker's shutdown deadline. Payloads are limited to 2 MiB and responses
to 64 KiB. Only HTTP 200 succeeds; a nonzero OTLP partial rejection fails the
send. Response JSON nesting is bounded before parsing. Errors never contain
the response, endpoint or authentication values. Export bypasses application
HTTP instrumentation to avoid recursively tracing itself.

## Validation and integration status

From the repository root:

```sh
cargo test --locked --manifest-path platforms/server/http/Cargo.toml
cargo clippy --locked --all-targets --all-features --manifest-path platforms/server/http/Cargo.toml -- -D warnings
cargo build --locked --features otel --manifest-path platforms/server/http/Cargo.toml --target x86_64-unknown-hermit
sh test/telemetry-collector.sh
```

Ordinary unit tests compile the adapter even without the feature, so the existing
HTTP crate ACL check covers it with the unchanged permissions: only this crate
has network access. Tests cover private/TLS policy, metadata variants, mixed
DNS answers, bounds, header injection, exact paths, pinned connections, redirect
refusal, deadlines, TLS failure and OTLP partial rejection. Host CI supplies a
fresh CA/server certificate to the existing positive TLS credential test and
runs the worker/adapter against the pinned official Collector, verifying decoded
traces, metrics and absence of authentication values from its logs.

`cargo ambit report` in this directory refreshes the committed default-feature
attack-surface report, which remains unchanged. The pinned report tool does not
select optional features. `cargo tree --locked -e normal,build --features otel`
adds only the two in-tree telemetry crates, with no new registry/Git packages or
build scripts, on Linux and Hermit. Their own reports cover those crates.

This library slice does not yet enable telemetry in generated applications.
Subscriber/log correlation, host instrumentation, deployment settings and secret
channel wiring, capability metadata/egress, no-op measurements and running-app
Hermit export remain part of [#331](https://github.com/eelcoh/punk/issues/331).
No generated host or language API changes here; no `oldest_host` bump is needed.
