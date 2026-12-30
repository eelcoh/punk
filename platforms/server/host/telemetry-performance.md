# punk-lang host telemetry performance

The accepted #331 comparison uses one checkout and generated app, compiled
with the host feature off and with `[telemetry] otlp = true`. Every `OTEL_*`
setting is absent in the disabled mode. Claude accepted this control in
[the method answer](https://github.com/eelcoh/punk/issues/331#issuecomment-8207830195):
a historical source/compiler build would mix in unrelated changes and is
not required. Native release measurements suffice; Hermit is not a benchmark
requirement.

## Method

Run the repository's [harness](../../../bench/telemetry-noop/README.md):

```sh
zig build
python3 bench/telemetry-noop/run.py --output /tmp/telemetry-performance.json
```

The fixture's only capability is `clock = true`. It has a plain two-byte
response and a route calling `Clock.now!` once. The measurement binary calls
its real generated `App::handle`, including ABI marshalling, request isolation,
response conversion and cleanup. Production host wiring and code are unchanged;
the binary reuses the generated telemetry startup/activation helper. A valid
incoming `traceparent` is supplied. There are no application log events,
databases, outbound application HTTP calls or client/listener round trips.

Three modes use two regular release binaries, with actual Cargo feature
validation excluding the test-only `sim` feature:

| Mode | Host feature | Endpoint | Purpose |
| --- | --- | --- | --- |
| `feature_off` | off | absent | Compiled-out control |
| `otel_unset` | on | absent | Disabled instrumentation acceptance |
| `otel_active` | on, same binary as unset | private local sink | Informative enabled cost |

Each workload has 30 fresh-process samples per mode and 10,000 warmup
requests per process. Off/unset runs are adjacent balanced pairs shuffled with
seed 331; active runs alternate before/after each pair. A pilot fixes a common
iteration count for the disabled pair, targeting 200 ms; active has a separate
count. After building, the app and its exporter threads share one selected CPU.
The Python sink is a separate process retaining the original allowed CPUs.
Affinity does not reserve a CPU from other programs.

The aggregate loop uses one pair of clock reads and records elapsed time and
iterations, giving amortized ns/request. Its off/unset paired median relative
change has a deterministic 5,000-resample paired bootstrap 95% interval. A
separate pass times 20,000 individual requests per process; pooled histograms
use fixed 10 ns upper-bound buckets and nearest-rank median/p99 over all
600,000 requests per workload/mode. These quantiles include timer overhead,
which is not subtracted. Histogram bookkeeping follows the end timestamp.
Individual latency is distinct from the p99 of batch averages, and the paired
interval uses the aggregate loop, not these individually timed requests.

The active sink accepts real OTLP JSON on a private OS-selected loopback port;
it counts received spans, metric posts and dropped-span totals without keeping
payloads. Every process validates responses and no Roc allocation growth.
Disabled modes require zero random draws and no exporter; enabled mode uses
the host's real `OsRandom`, requires ID draws and one exporter, and proves
received plus dropped spans account for every exercised request. Linux checks
`/proc/self/task`, including no worker after shutdown. The random wrapper's
atomic draw counter adds observer cost in active mode. Startup, warmup and
shutdown flush are outside both measurement passes.

## Interpretation and CI

The enabled workload saturates the host, including real queueing and export,
against a minimal local HTTP sink. Queue overflow is expected under this load
and is reported per process; do not mistake it for complete trace delivery.
These are handler latencies, not collector delivery latencies. Enabled numbers
are informative only: they do not model production TLS, remote network latency,
collector storage, or all host capabilities. The separate
[Collector acceptance](telemetry-acceptance.md) verifies protocol and generated
native/Hermit integration, including [pool checkout metrics](telemetry-pools.md).

Scheduling, CPU frequency, layout, thermal state and concurrent work can affect
even pinned measurements. A small negative estimate does not establish a
telemetry speedup; a small positive one does not establish a repeatable
regression. This method cannot prove exactly zero overhead universally.
Inspect raw samples and intervals and repeat under controlled conditions when
a difference needs investigation.

`test/ci.sh examples` runs a short three-mode functional smoke, including
feature, response, allocation, worker and received/drop checks. Neither PR CI
nor its scheduled runs use timing thresholds. Full measurements remain
manually runnable; no additional weekly full compiler/release-build workflow
is added before the cost and usefulness of recurring samples are established.
The original two-mode run is preserved with its own revision in the harness
README; it predates the individual latency and enabled-export passes.
