# punk-lang Hermit telemetry regression

Run `sh test/hermit-telemetry.sh` from the repository root after building
`zig-out/libexec/punk-secrets` and the production warn-level Hermit loader
(`sh test/hermit.sh` provides both in CI). Set `HERMIT_LOADER` and `PUNK_SECRETS`
to reuse those artifacts locally. The script uses the pinned official
Collector through `test/telemetry-collector.sh`; its documented container engine,
port and container-name overrides apply here too.

The fixture links the actual vendored kernel, HTTP transport and feature-gated
`punk_server::telemetry` startup helper. It installs the production subscriber
stack and starts its prepared exporter. Deterministic IDs and the authentication token are test values only.
It first completes two concurrent exchanges on clones of one application
Client. A fixture-only warmup exchange first waits for the kernel's asynchronous
DHCP configuration (bounded to ten seconds). The concurrency receiver then waits
for both connections before replying to either; a serialized client still fails.
It also sends to a receiver that accepts authentication but never replies. A one-second send deadline must
return in less than two seconds; fifty retries and dropping the transport
must finish in less than one second while the peer remains open. The harness
rejects an additional connection, authentication in guest/Collector logs and
kernel/loader command-line dumps. Collector debug output must contain the
guest's service and exact trace/span IDs. The guest log must carry those same
IDs through the installed fmt layer.

Auth travels exclusively through the existing `punk-secrets serve`/`bridge`
channel. Only non-secret endpoint addresses appear in QEMU arguments. Cleanup
stops the owned QEMU/helper processes, receiver thread and Collector container;
it never searches for or terminates another test's processes. Native unit tests also fill all eight shared app slots, check the distinct
`busy` error, and prove one completed exchange frees capacity while the other
seven remain blocked. OTLP retains its own one-slot pool. No database or
application compiler archive is needed. This is a standalone transport fixture;
the same harness now also runs [generated native/Hermit query acceptance](../../platforms/server/host/telemetry-acceptance.md)
when Postgres is configured. Build the compiler first and set
`PUNK_TEST_POSTGRES` (with `PUNK_REQUIRE_POSTGRES=1` to require this coverage).

The harness boots the image twice. In both runs a `punk_server::Handler` stays
in flight until the harness sends the existing serial shutdown line. Only after
`Draining` starts does that handler finish its typed span and record request
metrics. The production `stop_on_shutdown_line_then` callback asserts the
handler has drained before calling the real telemetry owner's `shutdown`.
The successful run must flush a span and metrics that the official Collector
decodes and exit 0. The second run points the exporter at a silent receiver;
it must attempt its flush and still exit 0 within the two-second flush budget
(with a small scheduling margin). QEMU encodes the guest's successful exit as 3.
The transport and shutdown have distinct expected silent connections; retries
must not create additional ones. The full regression retains log correlation
for both tracing and legacy log, secret-channel privacy and app concurrency.

This invokes a real host `Handler`, subscriber, exporter, transport and kernel;
the standalone fixture supplies its own typed boundaries. The separate generated
application acceptance checks real automatic request/query boundaries and both
context modes through the same pinned Collector. The ambit pin is the merged
Hermit-hook commit `e0eee90d0fee28acfd9083d9f12b1af037612c3b` (ambit PR #11),
following the explicit architectural approval on #331. Production generated
hosts with telemetry use the post-drain callback; the disabled path keeps the
source-compatible no-callback wrapper. This acceptance-only change needs no
`oldest_host` bump. No dependency versions or ACL permissions
change; this test-only slice leaves the attack-surface reports unchanged.

For a repeated real-guest check, run
`PUNK_TELEMETRY_HERMIT_TRIALS=20 sh test/hermit-telemetry.sh`. Each trial boots
both the successful-Collector and silent-receiver guests. The default is one
trial; the override accepts 1–100. Every guest must exit successfully and meet
the same timing, privacy and concurrency assertions.

The fixture's native app receiver deliberately queues an empty connection
before releasing warmup, reproducing a startup attempt that was cancelled
before sending headers. It must keep serving after that EOF; only two complete
non-warmup requests count toward the concurrency barrier. An aborted warmup
response is also discarded. This fixes a separate receiver-lifecycle bug; it
does not retry the actual concurrent requests or extend their deadlines.
Failure output includes only fixed receiver progress tags, never raw headers.

The production exporter uses polling receives on Hermit to avoid the vendored
kernel's timed-futex timeout/wake race ([#598](https://github.com/eelcoh/punk/issues/598)).
The worker and shutdown owner keep their existing deadlines and 20ms cadence;
native blocking receives are unchanged. No kernel or ambit exit-path patch is
part of this workaround.
