# punk-lang telemetry subscriber

This crate builds the `tracing` subscriber for [#331](https://github.com/eelcoh/punk/issues/331)
under [ADR 0031](../../../docs/adr/0031-host-level-opentelemetry.md). It combines
an INFO-level `tracing-subscriber` fmt layer with typed host-boundary export
through the [bounded worker](../telemetry-runtime/README.md). It does not read
settings, authorize endpoints, start workers or install a global subscriber.
The `punk-server` helper owns startup and global installation;
ambit's API remains unchanged.

## Typed boundaries

Construct `Telemetry` with the recorder from an authorized exporter, build its
subscriber with the desired writer and ANSI setting, and use that same handle
for boundaries. The host will install it once with `SubscriberInitExt::try_init`
before serving; a conflicting global subscriber must fail startup cleanly. Each boundary accepts a validated protocol `Context` and bounded
`Operation`. It creates a static `tracing` span and stores the typed state in
registry extensions. It never interprets tracing metadata, names, field maps,
`record` updates, log messages or span events as OTLP inputs. Unrelated library
spans are ignored by export, including spans nested under a request.

Keep a boundary alive through its operation, enter `boundary.span()` while
running synchronous work, then call `finish` with the final bounded status and
failure category. For asynchronous work, instrument the future with a cloned
tracing span; do not hold an entered guard across an await. `current_context()`
finds the nearest typed boundary through unrelated nested spans. The host still
supplies fresh local IDs and chooses incoming traceparent link/continue mode.
No raw path, SQL, query value, secret, header map or arbitrary attribute API
exists here.

A finished boundary fixes its end timestamp using monotonic elapsed time, so
retained tracing span clones do not extend its duration. The final reference
closing removes the state and enqueues it exactly once with `Recorder::span`,
after releasing the registry lock. It never waits for export or queue space.
Dropping an unfinished boundary during unwind records only the fixed `trap`
category; panic text is not retained. Unsampled boundaries provide correlation
but enqueue no span. Callers must drop all operation spans before exporter
shutdown after draining handlers; a retained span cannot export after shutdown.

## Logs and disabled mode

Events associated with a typed boundary receive a `trace_id=... span_id=...`
prefix, followed by the existing fmt log format. Context selection honors an
event's explicit parent, including `parent: None`, or its current tracing scope.
IDs come exclusively from typed context, never fields that could spoof them.
The nearest typed child supplies the active span ID; outside requests no IDs
are added. Native hosts may retain ANSI output; Hermit selects `ansi=false`.
The ordinary fmt layer still logs its normal fields/messages, so existing host
sanitization remains required. Nothing turns those logs into exported span
attributes or OTLP events.

`Telemetry::default()` is disabled. Boundary creation returns `Span::none()`
without allocation, registry lookup, clock reads, threads or export state;
`current_context()` returns `None`. Its subscriber retains ordinary INFO-level
fmt logs without an export layer or correlation fields. Future host wiring must
select this handle when the endpoint is absent/empty and skip ID generation,
start no exporter, and keep the non-otel entry point unchanged.

## Validation and integration status

```sh
cargo test --locked
cargo clippy --locked --all-targets -- -D warnings
cargo build --locked --target x86_64-unknown-hermit
cargo ambit report
cargo ambit check
```

Tests exercise request/query parenting, generic-field privacy, explicit event
parents, untyped nested spans, simultaneous request scopes, retained span
references, disabled and unsampled behavior, and fixed failure categories on
unwind. Each active fixture drains the actual bounded worker to a controlled
transport. No process-global subscriber is installed by tests. Host CI and the
ambit stage include this crate.

Dependencies are the two in-tree telemetry crates plus the tracing facade and
subscriber already used by ambit's logger. The separate lockfile uses
`pin-project-lite` 0.2.19; 0.2.18 in older host lockfiles is yanked. Those other
lockfiles are unchanged here. The cackle policy grants no runtime environment
APIs to this helper or its telemetry dependencies, and no filesystem, network
or process APIs to any runtime dependency. The fmt dependency receives `env`
because `Layer::default` reads `NO_COLOR` once before the explicit ANSI override;
cackle grants that API class to the package and cannot limit it to one variable.
This preserves the existing ANSI-capable fmt logger. Endpoint and authentication
settings remain supplied by host startup. Proc macro tooling retains its
build-time permissions. The generated attack-surface
report records both Linux and Hermit graphs.

This slice changes no generated host, so no `oldest_host` bump or language API
is needed. Runtime settings/secret channel, the feature-gated `punk-server`
startup helper, actual boundary instrumentation and capability metadata, no-op
measurements and running-app Collector/Hermit export remain within #331.

## Native deployment logging

The standalone `subscriber` builds only the formatter when default features
are disabled; the `otel` feature adds typed context/exporter integration.
`Telemetry::subscriber_with_format` selects plain or Cloud Logging JSON without
starting export. The generated hosts enable `punk-server`'s `logging` feature to use the same
formatter with telemetry disabled, and the generated native wiring reads `LOG_FORMAT=plain|json` before
lockdown. Plain is the default; native wiring enables ANSI only for a terminal
without `NO_COLOR`. JSON always escapes control characters and writes one line
per event, with severity, RFC 3339 time, message, target and an event-fields
object. Existing `Log` sanitization and opaque-secret formatting still apply.
Only typed boundaries supply trace/span correlation; generic event/span fields
cannot forge context, and arbitrary span fields are not copied into JSON.
No raw path is inferred as a route. Existing unsampled context can correlate
logs without exporting a span. See the [server deployment guide](../README.md#on-cloud-run).
