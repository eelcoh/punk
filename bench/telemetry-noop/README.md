# punk-lang disabled host telemetry benchmark

This compares the real request handler of one compiler-generated server in
two builds of the same checkout:

- `feature_off`: no telemetry declaration, no host `otel` feature.
- `otel_unset`: `[telemetry] otlp = true`, host `otel` enabled, every `OTEL_*`
  variable absent from the benchmark process.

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

Every process validates the response checksum, zero random/ID draws and no
growth in Roc request allocations. Linux checks `/proc/self/task` before and
after timing and refuses a `punk-otel` exporter thread. Thread inspection is
reported as unavailable on other platforms. Startup and warmup are excluded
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

Useful options:

```sh
python3 bench/telemetry-noop/run.py --rounds 50 --target-ms 300 --cpu 3 \
    --seed 331 --output /tmp/telemetry-noop.json
python3 bench/telemetry-noop/run.py --smoke
```

The report records raw paired elapsed times, iteration counts, source revision
and dirty status, compiler/fixture/runner/harness/binary hashes, actual host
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
boundaries, privacy and disabled-export behavior. Historical source/compiler
builds would answer a different comparison and must be identified separately.

## CI

`test/ci.sh examples` runs `--smoke`. It builds both variants, runs the fixture's
punk API tests, verifies feature selection and executes the response/no-ID/
no-leak/no-exporter checks. Smoke timings are explicitly marked as such and
are not performance evidence. CI applies no timing threshold on shared runners.

## Recorded measurement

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
This evidence does not establish exactly zero overhead at every host boundary,
nor substitute for a historical before/after comparison. Acceptance of the
same-revision control is tracked in the
[#331 method question](https://github.com/eelcoh/punk/issues/331#issuecomment-8207571471).
