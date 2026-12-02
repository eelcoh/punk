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
