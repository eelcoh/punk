# ADR Proposal: MongoDB on the Hermit Server

- **Status**: Proposed
- **Context**: [#151](https://github.com/eelcoh/punk/issues/151), the Hermit
  server and the Mongo-backed shortener

## Context

The Postgres server uses patched Tokio, socket2, ring, and whoami for
`x86_64-unknown-hermit`. The shortener uses MongoDB Rust driver 3.10.2.
This spike checked `platforms/server/mongo` against the Hermit standard
library for Rust 1.97.1, with the existing Tokio, socket2, and ring patches.

The check fails in `tokio::process`: its platform implementation is
available on Unix and Windows, and Hermit has no process API.
`cargo tree -e features -i tokio --target x86_64-unknown-hermit` traces
the feature to MongoDB's unconditional Tokio dependency. Disabling the
driver's `dns-resolver` feature produces the same failure. The driver
uses the process API to launch `mongocryptd` for client-side field-level
encryption. punk's Mongo host leaves that driver feature disabled.

There is a second transport issue. The driver asks socket2 for TCP
keepalive on every outgoing connection, and propagates the error.
Hermit supports TCP_NODELAY. Its socket API rejects TCP keepalive, so
the driver needs to skip that optional setting there, as the Postgres
wiring already does for its own connections.

## Spike result

The Mongo host passed `cargo check` for Hermit with a temporary copy
of the driver that omitted Tokio process support and skipped TCP
keepalive on Hermit. This run disabled SRV resolution and retained
the driver's Rustls backend. It checked the library and its dependencies,
so no server executable was linked or booted.

With the patched driver and the current `dns-resolver` feature enabled,
the check reaches MongoDB's resolver and fails because Hickory's
`TokioResolver::builder_tokio` is unavailable on Hermit. That builder
loads system resolver configuration. To support SRV later, the driver
would need an explicit resolver configuration or a Hermit-compatible
source for it.

To reproduce the baseline in a disposable checkout, install the Hermit
standard library as in the Postgres example and run from the repo root:

```sh
cargo check --manifest-path platforms/server/mongo/Cargo.toml \
    --target x86_64-unknown-hermit \
    --config 'patch.crates-io.ring.path="platforms/server/hermit/vendor/ring"' \
    --config 'patch.crates-io.socket2.path="platforms/server/hermit/vendor/socket2"' \
    --config 'patch.crates-io.tokio.path="platforms/server/hermit/vendor/tokio"'
```

For the patched check, add `patch.crates-io.mongodb.path` pointing to a
local copy of MongoDB 3.10.2. Move `process` from its Tokio dependency
features to `tokio/process` under `in-use-encryption`, and exclude Hermit
from the keepalive block in `src/runtime/stream.rs`. Remove
`dns-resolver` from punk's MongoDB feature list to run the check with
explicit addresses only.

## Options considered

- Patch the official driver to request Tokio's process feature only
  when it needs to spawn `mongocryptd`, and skip TCP keepalive on
  Hermit. This preserves the driver, including its replica-set and
  transaction code. Carry the minimum driver delta until upstream
  provides equivalent target support.
- Extend the Tokio and Hermit layers to emulate processes or report
  process calls as unsupported. This expands the change across shared
  infrastructure for a capability the server does not use.

## Proposed decision

Keep the official driver and reuse the Postgres dependency patches.
Use target-specific Cargo features to disable SRV resolution on Hermit
while retaining it for the native server. Start with a `mongodb://`
URI containing an explicit address and replica-set name. Test TLS and
hostname resolution separately. The QEMU test should explicitly set
`tls=false` for its private, unencrypted test replica set because the
host enables TLS by default for non-loopback addresses.

## Validation still needed

- Build and link the shortener for `x86_64-unknown-hermit`. Boot it in
  QEMU against a replica set whose advertised address is reachable
  from the guest. Exercise HTTP create, redirect, and removal,
  including the removal transaction.
- Reuse that wiring when adding Mongo to the server scaffold. The
  current `punk new server --db` accepts only `postgres`. Coordinate
  Mongo scaffold support with [#128](https://github.com/eelcoh/punk/issues/128).
- Document the tested deployment configuration in the server README
  and unikernel tutorial once the end-to-end test passes.
