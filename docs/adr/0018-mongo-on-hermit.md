# ADR 0018: MongoDB on the Hermit Server

- **Status**: Accepted (2026-12-07)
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

- **Patch the official driver.** Preserves the tested driver and its
  replica-set and transaction code. Requires maintaining a temporary
  vendored delta and testing upgrades on Hermit.
- **Extend Tokio and Hermit with process support.** Could build the
  unmodified driver. It expands shared infrastructure for a capability
  the punk host does not use and would still leave keepalive and
  resolver compatibility to solve.

## Decision

Keep the official driver and reuse the Postgres dependency patches.
Vendor MongoDB driver 3.10.2 in `platforms/server/hermit/vendor/mongodb`.
Record both changes in its `PATCHES.md`: enable Tokio process support
only with in-use encryption, and skip TCP keepalive on Hermit. Link an
upstream issue for each change, opening one if an existing issue
does not cover it. Drop each patch once an upstream release contains
the equivalent fix. Dependabot cannot update the vendored copy; bump
it manually and run the Hermit QEMU job.

Use target-specific Cargo features to disable SRV resolution on Hermit
while retaining it for native servers. Verify the resolved Tokio and MongoDB
features with `cargo tree -e features --target x86_64-unknown-hermit`
and the equivalent native invocation. If the dependency layout unifies
the features, use an explicit Hermit mode in the Mongo host and test
that the generated Hermit build excludes SRV.

On Hermit, reject `mongodb+srv://` at startup with “SRV isn't supported on
Hermit; list the replica-set hosts”. Test the diagnostic without contacting
the database. A regular `mongodb://` URI lists addresses and a replica-set
name.

The host continues to enable TLS by default for non-loopback addresses.
The private, unencrypted QEMU test replica set explicitly uses
`tls=false`. Deployment examples use TLS. Test TLS and hostname resolution
separately from basic replica-set access.

### Hermit Tokio reactor amendment (proposed)

Enable the vendored Tokio `hermit-nonblocking-poll` feature in the Mongo
Hermit example. Its reactor polls readiness with a zero timeout, then
sleeps up to 10 ms when there are no events. The QEMU runs stalled during
Mongo schema setup or document reads with blocking polls, even when the
driver monitored the replica set in polling mode. The Mongo driver runs
monitoring, connection-pool and timer tasks alongside database requests.
Hermit tracks a matching timed-wait symptom in [kernel #2639](https://github.com/hermit-os/kernel/issues/2639). The exact interaction with the Mongo workload is still unverified.

The Postgres notes API already passes with the existing reactor, and
enabling the workaround for Postgres caused its QEMU startup to stall.
Leave the option off for Postgres. Remove the workaround when the
Mongo and Postgres QEMU tests pass reliably with blocking polls.

## Consequences

- An idle Mongo reactor can wake about 100 times per second. A task
  woken from another thread can wait for the current sleep to end,
  adding up to about 10 ms of scheduling latency.
- On Hermit the driver relies on its server-monitoring heartbeat
  (10 seconds by default) and operation timeouts to detect a peer
  that stops responding, without TCP keepalive.

- Build and link the shortener for `x86_64-unknown-hermit`. Boot it in
  QEMU against a replica set whose advertised address is reachable
  from the guest. Exercise HTTP create, redirect, and removal,
  including the removal transaction.
- Reuse that wiring when adding Mongo to the server scaffold. The
  current `punk new server --db` accepts only `postgres`. Coordinate
  Mongo scaffold support with [#128](https://github.com/eelcoh/punk/issues/128).
- Document the tested deployment configuration in the server README
  and unikernel tutorial once the end-to-end test passes.
