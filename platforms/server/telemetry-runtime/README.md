# punk-lang bounded telemetry exporter

This is the worker/queue part of [#331](https://github.com/eelcoh/punk/issues/331),
under [ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md). It uses the
privacy-safe span and metric types from the in-tree `punk-server-telemetry`
crate. There are no registry or Git dependencies, no endpoint/environment
parser, no network implementation and no subscriber in this crate.

## Request boundary

`Recorder::default()` is disabled and creates no allocation, lock or thread.
The host must keep this recorder when the endpoint is absent or empty.
`Exporter::start` is explicit: call it only after authorizing a configured
endpoint. It creates one worker and returns a cloneable recorder plus a
separate exporter owner. Dropping a recorder never waits for the worker.

`Recorder::span` uses only `SyncSender::try_send` into a channel holding at
most **2048 spans**. It never waits for queue space or takes the metrics lock.
The worker holds at most another **64 spans** in its current batch. A full or
disconnected queue, or a stopped exporter, rejects a span and increments a
saturating atomic drop counter. Overflow does not grow the queue or retry on
the request thread. Failed export requests are counted separately from queue
rejections; a successful enqueue does not promise successful delivery.

Metric updates accept only fixed protocol enums and take a brief non-I/O
mutex. The worker allocates a snapshot before locking, copies into its reused
storage with `Metrics::clone_from`, and releases the lock before encoding or
transport. No network I/O, formatting, user callback or allocation happens
under the aggregation lock. Timestamps never decrease even if the wall clock
moves backwards. Counters stay cumulative across failed exports.

## Worker and shutdown

The worker sends a trace batch at 64 spans, or flushes a smaller batch every
5 seconds. Every 5 seconds it also sends cumulative metrics, including the
queue drop count. Each send receives an absolute monotonic deadline at most
2 seconds away. There is no trace retry loop: a failed batch is discarded;
metrics retain their cumulative totals for the next scheduled snapshot.

The host must stop admission and drain handlers before `shutdown`. Shutdown
marks the exporter stopped, drains at most the fixed queue capacity and makes
one final best-effort flush with a single overall 2-second deadline. Live
recorder clones cannot keep shutdown waiting for a channel disconnect. Both
explicit shutdown and dropping the exporter owner wait at most that budget.
A worker is joined only after it has finished. If a defective transport ignores
its deadline, shutdown returns `TimedOut` and detaches that one worker; it
cannot forcibly interrupt foreign synchronous I/O. Correct transport deadline
enforcement is still required. No thread is spawned just to enforce a timeout.

On Hermit, both channel receivers (worker input and shutdown completion) use
`try_recv` with short sleeps capped by their absolute deadline. Hermit 0.13.2's
timed futex wait can leave a handle in its parking lot after the scheduler has
made that task ready; a concurrent channel wake can then panic in
`BlockedTaskQueue::custom_wakeup` instead of finishing shutdown
([kernel follow-up #598](https://github.com/eelcoh/punk/issues/598)). Avoiding timed
channel parking here requires no kernel patch, extra thread or permission.
Native receivers keep their blocking timed wait. Hermit's existing 20ms poll
cadence remains the cap, so idle wake-ups do not increase; a newly queued span
can wait up to one poll before the worker observes it. The shutdown budget is
still two seconds, and the disabled path creates no worker or polling state.

`Transport::send` receives only a signal (`/v1/traces` or `/v1/metrics`), bounded
JSON and a deadline. Its error has no string/body payload. The
[`punk-server-http` adapter](../http/README.md) implements this boundary with
startup DNS/IP authorization and pinned addresses, then enforces the deadline
across connect, TLS, write and read. It refuses metadata addresses and redirects,
requires TLS for public endpoints and explicit opt-in for private endpoints.
The trait alone does not provide these guarantees; other implementations must
enforce their own deadline and destination policy.

## Validation and remaining work

```sh
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
cargo ambit check
cargo build --locked --target x86_64-unknown-hermit
```

Tests use controlled transports to hold the worker in a send while producers
fill exactly 2048 slots, reject overflow and update metrics without waiting.
They cover disabled recording, cumulative periodic metrics, final partial
batches, live recorder clones, failures without trace retries, owner Drop and
bounded shutdown against a transport that deliberately ignores its deadline.
The test releases that transport and waits for worker cleanup afterwards.

Host CI runs these tests; the ambit stage checks both crates. The existing
real-Collector conformance test covers the protocol's trace/metric JSON and
exports through this worker with the HTTP adapter.
This slice changes no generated host, so no `oldest_host` bump or language API
is needed. The [subscriber helper](../telemetry-tracing/README.md) provides typed boundary
export and log correlation. [Host startup parsing](../host/telemetry-startup.md)
keeps authentication separate from application settings. Runtime configuration
wiring, subscriber startup, boundary instrumentation, no-op measurements and Hermit end-to-end export
remain on #331. It does not enable telemetry in a running app.

## Prepared startup

`Exporter::prepare` returns a recorder and an owned `Prepared<T>` without
spawning a worker or calling the authorized transport. Recording before start
uses the same bounded queue. Dropping that state closes the queue and releases
the transport synchronously; late records are refused. `Prepared::start` starts
the one worker and returns its exporter owner. The existing `Exporter::start`
remains the one-step equivalent. This lets the host install its subscriber and
apply egress restrictions before creating the worker, and fail subscriber
installation without accidentally sending telemetry.
