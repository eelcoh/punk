# punk-lang Hermit telemetry regression

Run `sh test/hermit-telemetry.sh` from the repository root after building
`zig-out/libexec/punk-secrets` and the production warn-level Hermit loader
(`sh test/hermit.sh` provides both in CI). Set `HERMIT_LOADER` and `PUNK_SECRETS`
to reuse those artifacts locally. The script uses the pinned official
Collector through `test/telemetry-collector.sh`; its documented container engine,
port and container-name overrides apply here too.

The fixture links the actual vendored kernel, HTTP transport and feature-gated
`punk_server::telemetry` startup helper. It installs the production subscriber
stack, starts its prepared exporter and shuts it down through its owner. Deterministic IDs and the authentication token are test values only.
It first completes two concurrent exchanges on clones of one application
Client. The receiver waits for both connections before replying to either.
It then exports one span and cumulative metrics, and sends to a receiver that
accepts authentication but never replies. A one-second send deadline must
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
generated application telemetry remains a later part of #331.
