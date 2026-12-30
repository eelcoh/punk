# Generated server telemetry acceptance

The generated Postgres workloads also verify nonzero pool checkout samples
after Collector decoding on native and Hermit, with only the fixed backend
attribute and no fabricated Mongo observations.

punk-lang's ADR 0031 acceptance uses both a tiny JSON receiver (the existing
native query/startup/Mongo/outbound and generated Hermit regressions) and the
pinned official OpenTelemetry Collector. Protocol fixtures alone cannot prove
that compiler-generated app wiring opens correlated request/query boundaries.

`test/telemetry-generated-collector.py` exercises a fresh Postgres server made
by `punk new server --db postgres`, with `[telemetry] otlp = true`. It reuses the
existing Postgres smoke app, replacing its raw-path log message with the fixed
message required by the telemetry privacy contract. It changes no host wiring
and adds no spans or telemetry imports to the application.

The app sends directly to the real Collector through the production subscriber,
bounded worker and HTTP transport. The harness parses the pinned debug exporter's
decoded resource/span/metric blocks, grouped by a unique service per run. It
checks both `link` and `continue` modes:

- Four real application requests produce exactly four server spans and four
  Postgres children; readiness/liveness/startup produce none. Insert/list/find
  shapes have distinct bounded query IDs. Revoking the test role's SELECT
  privilege makes the fourth request return 503 with a fixed database failure.
- Fresh child IDs and trace/parent relationships survive Collector decoding.
  Child timestamps are contained in their request, and nanoseconds are parsed
  as integers beyond JavaScript's exact integer range. Default link mode keeps
  a fresh trace with the remote link; continue mode inherits only the supplied
  trace and remote parent.
- Decoded cumulative RED counters count four requests and one 5xx, with route
  `UNMATCHED`. Request bodies/paths/queries, cookies, authorization, baggage,
  tracestate, database credentials and collector credentials stay out of both
  Collector output and application logs. Host log IDs match exported requests.

The native binary shuts down with SIGTERM. When the existing Hermit harness
provides `HERMIT_LOADER` and `PUNK_SECRETS`, the same generated app is built for
`x86_64-unknown-hermit` and both modes run in QEMU too. All database credentials
and host telemetry settings travel through the one-shot startup secret channel,
not QEMU boot arguments. The isolated loopback Postgres service is reached via
QEMU's private host gateway, with explicit `sslmode=disable` when the test URL
has no TLS mode; caller-supplied modes are preserved. Production TLS policy
and the separate Hermit TLS tests are unchanged. The ordinary serial shutdown line triggers bounded
post-drain export, and the secret socket must be revoked. No kernel, ambit API,
application API, capability grant or host-floor change is needed.

Run `zig build`, set `PUNK_TEST_POSTGRES` to a test database owner, then run:

```sh
PUNK_REQUIRE_POSTGRES=1 sh test/telemetry-collector.sh
```

The existing Collector script retains its image digest and protocol/metric/
overflow/negative-decoder checks. It owns a loopback-only random port and removes
its own container on exit. Set `PUNK_CONTAINER_ENGINE=podman` when appropriate;
its container/name/port overrides remain supported. An explicit `json-file` log
driver preserves the large overflow debug burst instead of depending on a
host journal's rate limit (the [Podman run reference](https://docs.podman.io/en/latest/markdown/podman-run.1.html)
documents `json-file` as an alias for `k8s-file`). It
changes neither telemetry delivery nor the assertions.

The `hosts` CI stage runs native generated acceptance with required Postgres.
The existing `hermit-telemetry.sh` supplies the pinned loader/helper and runs
native plus generated Hermit acceptance against the same Collector. Direct edits
to the new Python harness select both stages. A local run without Postgres may
skip this database acceptance; `PUNK_REQUIRE_POSTGRES=1` makes omission an error.
Unique database/role names, ports, service names, containers and owned process
handles keep simultaneous runs separate; cleanup drops only that run's database
and role and stops only its own server/QEMU/helper.

The host also records [verification outcomes](telemetry-verification.md) and
[pool checkout durations](telemetry-pools.md), with fixed labels and disabled
paths tested separately. The existing protocol fixtures still cover exact
fixed 64-bit metric values and negative JSON decoder cases; this generated
workload adds real host-boundary evidence.

The [disabled telemetry benchmark](../../../bench/telemetry-noop/README.md)
compares the real generated request handler with the feature off and with the
feature enabled but every `OTEL_*` setting unset. Its recorded native run found
no slowdown in the plain-response and one-clock-call workloads, and verifies
no exporter thread, IDs or Roc allocation growth. Raw paired timings and the
measurement limits are committed. Claude accepted the same-revision control;
the [performance guide](telemetry-performance.md) describes the additional
active local-export mode and individual request median/p99 measurements.
These are native handler measurements, not a guarantee for every workload or
a measurement of Collector delivery latency.

## Implementation evidence for ADR 0031

The accepted [ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md)
remains the decision record. Implementation status is documented here rather
than editing its accepted text or checklist.

| Acceptance area | Implementation and verification |
| --- | --- |
| Project opt-in and review | `test/telemetry-startup.py` checks the declaration, generated feature and reviewed capability output; host tests cover reserved settings. |
| Native and Hermit startup | Generated native and Hermit startup regressions exercise host-only settings, endpoint authorization, disabled behavior and the ADR 0026 secret channel. |
| Correlated requests and queries | The small generated receiver tests and official Collector acceptance described above verify real request/query children, both context modes, log correlation and fixed labels. |
| Protocol and metrics | `test/telemetry-collector.sh` verifies the pinned official Collector's traces, metrics, IDs, 64-bit values, timestamps, overflow and negative-decoder cases. |
| Privacy and bounds | Host ingress, query, outbound, verification and transport tests cover fixed attributes, strict parents, no-ID disabled paths, secret redaction, bounded queues, TLS and private/public/metadata endpoint policy. |
| Verification and pools | [Verification outcomes](telemetry-verification.md) and [pool checkout metrics](telemetry-pools.md) cover the remaining counters and durations without secret or connection labels; #643's full CI included actual ACL checks and all four generated native/Hermit Collector modes. |
| Disabled performance | The [performance guide](telemetry-performance.md) records all three modes, raw paired timings, individual median/p99, active receive/drop totals and the measurement limits. |
| Operational documentation | [Security](../../../docs/security.md), the [server guide](../README.md), [settings tutorial](../../../docs/tutorial/src/settings.md#host-telemetry) and [endpoint recipe](../../../skills/punk-endpoint/SKILL.md) explain the declaration, settings, privacy, egress and deployment rules. |
| Supply chain | Committed ambit reports were regenerated with the production host changes; the measurement harness adds no production crate, API or OS grant. |

Claude's [review of the recorded benchmark](https://github.com/eelcoh/punk/pull/645#pullrequestreview-6554832603)
accepts the evidence for the final disabled-performance criterion within its
stated limits. Negative paired estimates are not proof of a speedup, and the
reported 40 ns clock p99 difference has no uncertainty interval. This status
records the implementation review; it changes no architecture decision.
