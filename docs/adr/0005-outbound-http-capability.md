# ADR 0005: Capability-Gated Outbound HTTP Client (`[capabilities.http]`)

- **Status**: Proposed (implements [#104](https://github.com/eelcoh/punk/issues/104))
- **Context**: Security model T5 & T7 (`docs/security.md`), Track 4 production-ready server platform

## Context

Real backend services frequently need outbound HTTPS calls—OAuth token verification, webhooks, payment APIs, or external data providers. Until now, `punk`'s server platform exposed no outbound network capability, keeping egress at zero by default (T5).

Opening an unrestricted HTTP client would undo that guarantee: any compromised logic or prompt-injected agent code could exfiltrate secrets to arbitrary hosts or perform Server-Side Request Forgery (SSRF) against cloud metadata services (`169.254.169.254`), loopback services (`127.0.0.1` / `::1`), or internal VPC hosts.

To support outbound HTTP without weakening `punk`'s capability model, egress must be:
1. Declared explicitly in `punk.toml` as an origin allow-list reviewed by a human (K6 / P501).
2. Enforced at runtime against `capabilities.json` with SSRF, DNS-rebinding, redirect, timeout, and response-size defenses, and mirrored in Linux `ambit-lockdown` port + DNS grants.
3. Deterministically testable in `Sim` / `expect!` with zero real network calls.

## Options Considered

### Manifest & API Surface

- **Option A: `[capabilities.http]` exact-origin allow-list + dedicated `Platform.HttpClient` module (chosen)**
  ```toml
  [capabilities.http]
  allow = ["https://api.example.com"]
  ```
  - Origins are exact `scheme://host[:port]` strings (`http` or `https`, no wildcards, no userinfo, no paths/queries/fragments). `P502` rejects invalid origins; `P501` requires `[capabilities.http]` whenever code calls `HttpClient.*` and statically checks string-literal URLs against `allow`.
  - Outbound calls live in a dedicated `Platform.HttpClient` module (`send!`, `get!`, `post!`) rather than adding effects to `Platform.Http`, so importing `Platform.Http` for request/response routing stays visibly pure.
  - *Pros*: Exact origins prevent wildcard subdomain takeover/exfiltration; separating `HttpClient` from `Http` makes egress immediately obvious in module imports and `punk review`.
  - *Cons*: Apps calling multiple subdomains list each origin explicitly (a feature for security review).

- **Option B: Add `Http.send!` / `Http.get!` directly to `Platform.Http`**
  - *Pros*: One fewer platform module.
  - *Cons*: Blurs pure incoming request/response helpers with network-egress effects.

- **Option C: Wildcard host patterns (`*.example.com`) or path prefixes**
  - *Pros*: More flexible manifest matching.
  - *Cons*: Wildcards widen exfiltration surface; path prefixes are fragile under URL normalization and path traversal (`..`). Exact origins are unambiguous at both compile time and runtime.

### Native Host Implementation

- **Option A: `pub trait HttpClient` in `punk-server` + separate `platforms/server/http/` (`punk-server-http`) crate over `TcpStream` + `rustls` (chosen)**
  - `punk-server` defines `HttpClient` and defaults `App` to `NoHttpClient` (mirroring `Database`/`NoDatabase` and `Documents`/`NoDocuments`), so servers that never make outbound HTTP calls compile zero TLS/HTTP client code.
  - `punk-server-http` reuses the exact `rustls`, `rustls-pki-types`, `webpki-roots`, and `ambit-lockdown` crates already used by `punk-server-postgres` (no `reqwest` or `hyper` dependency tree).
  - Resolves DNS once, rejects private/loopback/link-local/CGNAT/unspecified/multicast/IPv4-mapped IPv6 addresses by default, connects directly to the validated `SocketAddr` with TLS SNI set to the allowed hostname (preventing DNS rebinding), never auto-follows `3xx` redirects, enforces connect/read/write timeouts and a hard response-size cap (default 1 MiB), and implements `ambit_lockdown::Grants` (`Grant::Connect(port)` + `Grant::Resolve`).
  - *Pros*: Small auditable TCB; zero extra transitive crates for apps already on Postgres; total control over DNS resolution, IP filtering, redirects, and byte caps.
  - *Cons*: HTTP/1.1 only (no HTTP/2 multiplexing or connection pooling in v1).

- **Option B: Depend on `reqwest` inside `punk-server`**
  - *Pros*: Full HTTP/2 and connection pooling out of the box.
  - *Cons*: Large dependency tree in the TCB of every server app (even apps with zero egress), and harder to guarantee single-resolution SSRF + DNS-rebinding immunity across internal pools and redirect hooks.

## Decision

Adopt **Option A** for both:
1. Add `[capabilities.http]` (`allow = [...]`) to `src/punk/capabilities.zig` (P501/P502 + `capabilities.json` `"capabilities"."http"."allow"`) and `src/punk/review.zig` (flagging newly declared origins as `[!]`).
2. Expose `Platform.HttpClient` (`Request`, `HttpErr`, `send!`, `get!`, `post!`) in `platforms/server/HttpClient.roc` and `platforms/server/main.roc`, and extend `Platform.Sim` with `Sim.httpReply!` and `Sim.down! HttpClient` / `Sim.up! HttpClient`.
3. Add `punk_server::HttpClient` / `App::with_http_client` / `Sim` stubbing in `platforms/server/host`, and implement the SSRF-safe native client + `ambit_lockdown::Grants` in `platforms/server/http/` (`punk-server-http`).

## Consequences

- **Zero egress by default**: Apps without `[capabilities.http]` cannot compile `HttpClient` calls (P501) and link zero outbound HTTP client code (`NoHttpClient`).
- **Defense-in-depth against SSRF and exfiltration**: Origin allow-listing is enforced both statically (for literal URLs) and dynamically in `punk-server-http`; DNS is resolved once with private/metadata IPs rejected; redirects are returned verbatim to the app rather than followed; Linux `Lockdown` restricts outbound TCP to only the allowed origin ports plus DNS.
- **Deterministic testing**: `expect!` tests and `Sim` simulations stub outbound responses via `Sim.httpReply!` and inject outages via `Sim.down! HttpClient` without touching the network.
- **Non-goals (v1)**: HTTP/2, connection pooling, and streaming responses larger than the configured byte cap.

## Amendment for secret request headers

- **Status**: Proposed (2026-12-26, [#362](https://github.com/eelcoh/punk/issues/362))
- **Context**: Server HTTP egress and secret handling (security model T3, T5 and T7)

### Context

A server needs to authenticate outgoing requests to services such as
SendGrid. The public `HttpClient.Request` stores headers as text pairs.
A setting read through `Config.secret` produces an opaque `Secret`, which
the app can pass to a capability. This proposal grants a specific HTTPS
origin permission to receive that credential in one request header.

### Options considered

- **A. Permit secret headers at every HTTPS origin in the HTTP allow-list.**
  This needs no extra manifest entry. Adding a regular HTTP destination
  would also grant it access to the app's outbound credentials.
- **B. Bind each outbound credential to exact HTTPS origins (proposed).**
  The app declares which named setting each destination may receive.
  Reviewers can see the grant independently of ordinary HTTP access.
  Each credential needs one manifest entry.
- **C. Give the app a string conversion or a general request interpolation
  operation.** This would let ordinary application code copy credentials
  into arbitrary text, including logs, error responses, URLs and bodies.

### Decision

Add an opaque `HttpClient.Header` with constructors
`HttpClient.textHeader name value` and
`HttpClient.secretHeader name prefix secret`. Add
`HttpClient.sendWithHeaders! headers request` for attaching these fields
to the existing request record. Ordinary `HttpClient.send!`, `get!`,
`post!` and the request's text-pair headers keep their existing API.
The prefix is public text supplied by the app. A typical call uses
`HttpClient.secretHeader "Authorization" "Bearer " apiKey`.

The optional manifest table declares grants by startup setting name.
Each credential sent in a header requires an entry.

```toml
[capabilities.http]
allow = ["https://api.sendgrid.com", "https://api.example.com"]

[capabilities.http.secret-origins]
SENDGRID_API_KEY = ["https://api.sendgrid.com"]
```

Normalize and validate each origin with the existing HTTP manifest rules.
The bound origins must be HTTPS members of `allow`. Record these grants
in the generated capabilities manifest and show new or widened grants
as escalations in `punk review`. The grant carries setting names and
origins. The host wiring still supplies values from its startup settings.

A `Secret` created by a named settings decoder carries its setting name
privately. The outbound host call carries the header name, the public
prefix and that setting name. The host resolves the value from its own
settings after authorizing the exact request origin. An unnamed secret,
a missing setting or an unapproved destination returns `not_allowed`.
Existing secret operations continue to use their current capability.
This amendment covers request header values only.

The client validates header names and values with its existing HTTP
rules. Reject a case-insensitive duplicate involving a secret header
with `invalid_request`. Malformed credential values produce a generic
diagnostic. After origin checks, the existing client checks the resolved
address and verifies TLS for the authorized host. Materialize the secret
header for the wire only. Each subsequent request goes through the same
authorization, including a request the app creates after receiving a
redirect. The existing redirect policy returns the redirect to the app.
[HTTP field values](https://www.rfc-editor.org/rfc/rfc9110.html#section-5.5), [redirect handling](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4).

### Consequences

The native and Hermit hosts can send a credential only to a declared
HTTPS origin. The destination is trusted with that value and controls
its response. The app can still use the same outbound client for its
ordinary requests.

The host and simulations represent secret fields separately from
ordinary text. Diagnostics, debug output, logs, traces and simulation
output contain at most the field name and a redaction marker. Sim exposes
enough request metadata for an assertion that a particular secret header
was present. It keeps using deterministic stubs and makes no live request.

Before merging the implementation, verify an authorized request with a
synthetic credential at a test HTTPS receiver. Verify that HTTP, an
unbound HTTPS origin, a missing setting and a duplicate field are refused.
Exercise the simulated header assertion and check diagnostic, log and
trace output for redaction. Include a regression for the existing
text-pair request path and run the existing native and Hermit host checks.
