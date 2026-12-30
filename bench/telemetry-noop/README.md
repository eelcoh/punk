# punk-lang disabled host telemetry benchmark

This compares the real request handler of one compiler-generated server in
two builds of the same checkout, in three runtime modes:

- `feature_off`: no telemetry declaration, no host `otel` feature.
- `otel_unset`: `[telemetry] otlp = true`, host `otel` enabled, every `OTEL_*`
  variable absent from the benchmark process.
- `otel_active`: the exact `otel_unset` binary, with the endpoint pointing
  to a private, ephemeral loopback OTLP JSON sink. This informative mode
  includes real random IDs, spans, aggregation, queueing and export work.

The compiled-out build is the control for the configured-but-disabled host
instrumentation. This is a same-revision comparison, not a historical compiler
comparison. It avoids attributing unrelated changes between old commits to
telemetry.

## Workloads and checks

`Main.punk` has a plain two-byte response and a second route that calls
`Clock.now!` once before returning that response. Both execute the real
`App::handle`, Roc ABI marshalling, request isolation, response conversion and
request cleanup. A valid `traceparent` header is supplied on every timed
request. There are no log events, database operations or external HTTP calls.
The fixture's only capability declaration is `clock = true`, included here
for review; no deployment policy is widened.

`runner.rs` is copied into `src/bin/` of the generated app as a measurement
binary. The generated library and telemetry startup/activation helper are
reused. Production wiring and telemetry code are not edited. A regular
release binary is used rather than a Cargo example, so the generated
test-only `sim` dependency cannot affect the measurement. Cargo's actual
`compiler-artifact` messages must confirm that `sim` is absent and that
`otel` is selected only for the second build.

Every process validates the response checksum and no growth in Roc request
allocations. Disabled modes require zero random/ID draws and no `punk-otel`
exporter thread. Active mode wraps the generated host's real `OsRandom` with
the same draw counter, requires IDs and one worker, verifies received traces
and metrics, and accounts for every request as a received or dropped span.
Linux inspects `/proc/self/task` and requires no worker after shutdown in all
modes. Thread inspection is reported as unavailable on other platforms.
Startup and warmup are excluded
from elapsed request-loop time. No listener or client runs, so network/client
throughput cannot hide a small host difference.

## Run

Build the checkout's compiler and use its pinned Rust toolchain:

```sh
zig build
python3 bench/telemetry-noop/run.py --output /tmp/telemetry-noop.json
```

Set `CARGO_TARGET_DIR` to your own absolute cache directory to reuse Rust
artifacts. Otherwise a private temporary target directory is removed at the
end. The temporary app and binaries are always removed. The harness strips
inherited `OTEL_*` and `PUNK_*` switches, selects this checkout's compiler and
Rust toolchain, and verifies that the generated dependency points to this
checkout's host. Custom `RUSTFLAGS`, release-profile overrides and cross
targets are refused for a controlled comparison.

By default, each workload uses 30 paired samples. A pilot chooses one fixed
iteration count for both variants, targeting about 200 ms per sample. Each
sample starts a fresh process with 10,000 warmup requests. The two execution
orders are balanced and shuffled with a recorded seed. On Linux, only the
measurement parent and its children are pinned to one allowed CPU after
builds finish; the original affinity is restored. This does not reserve the
CPU from other processes.

The off/unset processes remain adjacent pairs; active mode alternates before
and after each pair. A separate pilot chooses the active iteration count to
avoid making the slower enabled workload dominate runtime. The sink is a
separate Python HTTPServer process, started before affinity changes so it
retains the original allowed CPUs. It accepts OTLP JSON without retaining
payloads, and counts trace/metric posts, received spans and cumulative drop
totals. It binds only `127.0.0.1` with an OS-selected port and is stopped on
exit. No other session's service or database is used.

Each measured process also runs a separate pass of 20,000 individually timed
requests (200 for smoke). Pooled per-request histograms use fixed 10 ns
upper-bound buckets and nearest-rank median/p99. The interval still comes
from the aggregate request-loop pairs, without per-request clock overhead.
Individual latencies include timer overhead, which is not subtracted; their
histogram bookkeeping follows the end timestamp. They are handler latency,
not delivery latency, and do not wait for export acknowledgement.

Useful options:

```sh
python3 bench/telemetry-noop/run.py --rounds 50 --target-ms 300 --cpu 3 \
    --seed 331 --output /tmp/telemetry-noop.json
python3 bench/telemetry-noop/run.py --smoke
```

The report records raw paired elapsed times, iteration counts, source revision
and dirty status, compiler/fixture/runner/harness/sink/binary hashes, actual host
features, release profile, Rust version, kernel, CPU model and affinity.
No credentials or environment-variable values are recorded.

## Interpret the numbers

The summary gives both median nanoseconds per request, the median paired
relative change, the control's median absolute deviation and a deterministic
5,000-resample paired bootstrap interval. These describe the samples of one
run. They are not a universal bound or proof that overhead is exactly zero.
Frequency scaling, scheduling, code layout, thermal state and concurrent work
can affect even a pinned process. Inspect the raw pairs and repeat on an idle
machine before interpreting a small difference as a regression.

This measures two small handler workloads on the recorded native machine.
It does not establish startup, listener, logging, database, external I/O or
Hermit performance. The separate functional telemetry tests cover those host
boundaries, privacy and disabled-export behavior. The active local sink is
not a Collector conformance test or a model of production TLS/network costs.
This saturated producer may overflow the bounded queue; the report retains
per-process drops rather than implying every span was exported. The app and
exporter compete on the selected CPU. The random counter's atomic increments
are also observer cost in enabled mode. Active results are informative, not
an acceptance gate. Historical source/compiler builds mix unrelated changes;
Claude accepted the same-revision control in
[#331](https://github.com/eelcoh/punk/issues/331#issuecomment-8207830195).

## CI

`test/ci.sh examples` runs `--smoke`. It builds both variants, runs the fixture's
punk API tests, verifies feature selection and executes disabled no-ID/no-exporter
checks plus active receive/drop/shutdown checks. Smoke timings are explicitly marked as such and
are not performance evidence. CI applies no timing threshold on shared runners.

## Original two-mode measurement

The [raw report](results/2026-12-30-linux-x86_64.json) was captured on
2026-12-30 at clean revision `9cc515b64d9a02708df12063b766508830b0f3ae`.
It used an Intel i3-1115G4, Linux x86-64, Rust 1.97.1, the generated release
profile (LTO, one codegen unit, abort on panic), CPU 3 affinity and 30 pairs
per workload. The compiler artifact was reused from the preceding pool-metrics
validation after verifying identical compiler source trees; its hash is recorded.

| Workload | Feature off, median ns/request | OTEL unset, median ns/request | Median paired change | Paired bootstrap 95% interval |
| --- | ---: | ---: | ---: | ---: |
| Plain response | 594.7 | 589.0 | -0.59% | [-1.04%, -0.07%] |
| One clock call | 625.3 | 622.3 | -0.80% | [-1.20%, +0.38%] |

The control's median absolute deviation was 0.61% and 0.66%, respectively.
Every response, feature-selection, no-ID, no-leak and no-exporter check passed.
No slowdown was observed in these two workloads. The negative estimates do
not establish a telemetry speedup: these are separately linked binaries, and
small layout and machine effects can change their timing. In particular,
the upper end of the clock workload's interval still allows a small slowdown.
This evidence does not establish exactly zero overhead at every host boundary.
The [accepted method and current three-mode results](../../platforms/server/host/telemetry-performance.md)
are documented beside the other host telemetry guides. This original raw
report predates the individual-latency pass and active-export mode; retain its
recorded revision when interpreting it.
