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

## Hermit deadlines

The vendored Hermit kernel does not implement `SO_RCVTIMEO` or `SO_SNDTIMEO`.
Its TCP connect waits even with `O_NONBLOCK`; closing a socket also waits for
the peer. Hermit therefore runs each complete authorized HTTP exchange,
including socket cleanup, in a lazy helper. Connected read/write and rustls
I/O use nonblocking polling with the same absolute deadline, sleeping at most
1 ms between attempts. Native socket timeouts and TLS verification are unchanged.

The application's `Client` has a fixed pool of **eight** unfinished exchanges,
shared by all its clones. Concurrent app requests can call different upstreams
without serializing behind one slow peer. A full pool returns `code = "busy"`
with a fixed capacity message immediately; an expired deadline still returns
`timeout`. No helper is spawned and no work is queued for a rejected call.
OTLP has a separate, single-slot pool because its own exporter is sequential;
a stuck collector does not consume any application slot.

A bounded result channel lets each caller return by its absolute deadline.
A permit stays with an unfinished exchange, including socket cleanup, after
its caller times out or drops. Kernel calls cannot be cancelled. A stuck helper,
socket and owned request may remain until the kernel returns; late results are
discarded and the slot becomes available automatically. OTLP's retained request
is bounded by the payload/header limits above. A stalled peer can suppress later
exports from that transport; an application loses only the occupied slot unless
all eight are stuck. Dropping the owner never joins helpers, which retain only
the pool's permit state, not a `Client` or receiver. No helper is created for an
unused client or disabled telemetry. Keep this pool small: the 1 ms polling
interval can wake roughly 1000 times per second per stalled exchange.

## Validation and integration status

From the repository root:

```sh
cargo test --locked --manifest-path platforms/server/http/Cargo.toml
cargo clippy --locked --all-targets --all-features --manifest-path platforms/server/http/Cargo.toml -- -D warnings
cargo build --locked --features otel --manifest-path platforms/server/http/Cargo.toml --target x86_64-unknown-hermit
sh test/telemetry-collector.sh
# Requires QEMU, the production secret helper and pinned warn-level loader:
sh test/hermit-telemetry.sh
```

Ordinary unit tests compile the adapter even without the feature, so the existing
HTTP crate ACL check covers it with the unchanged permissions: only this crate
has network access. Tests cover private/TLS policy, metadata variants, mixed
DNS answers, bounds, header injection, exact paths, pinned connections, redirect
refusal, deadlines, TLS failure and OTLP partial rejection. Host CI supplies a
fresh CA/server certificate to the existing positive TLS credential test and
runs the worker/adapter against the pinned official Collector, verifying decoded
traces, metrics and absence of authentication values from its logs. Hermit CI
also boots the real worker/transport against that Collector. It loads auth via
the existing one-shot secret channel, verifies a stalled response returns
within budget, and proves repeated sends neither wait for socket cleanup nor
open more connections. Native unit tests separately cover late-result disposal,
recovery, shared pool saturation and slot recovery, nonblocking I/O, and dropping
an owner during blocked socket cleanup. The actual Hermit fixture requires two
concurrent exchanges on clones of one application Client to finish; neither
receives a response until both have connected.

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
