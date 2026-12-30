//! ADR 0031's subscriber building block. Only typed host-boundary state is
//! exported; tracing fields, events, messages and metadata are never converted
//! into OTLP. punk-server owns startup/global installation and log policy.
#![forbid(unsafe_code)]

mod logging;
pub use logging::LogFormat;

#[cfg(feature = "otel")]
use punk_server_telemetry::{Context, Database, Failure, Operation, Span};
#[cfg(feature = "otel")]
use punk_server_telemetry_runtime::Recorder;
use std::fmt;
#[cfg(feature = "otel")]
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
#[cfg(feature = "otel")]
use tracing::span::Id;
use tracing::{Event, Subscriber};
use tracing_subscriber::{
    Registry,
    filter::LevelFilter,
    fmt::{self as log_fmt, FmtContext, FormatEvent, FormatFields, MakeWriter, format},
    layer::SubscriberExt,
    registry::LookupSpan,
};

#[cfg(feature = "otel")]
use tracing_subscriber::{Layer, layer::Context as LayerContext};

/// Plain/JSON logging without an exporter dependency or any trace state.
pub fn subscriber<W>(writer: W, ansi: bool, format: LogFormat) -> impl Subscriber + Send + Sync
where
    W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
{
    Registry::default().with(LevelFilter::INFO).with(
        log_fmt::layer()
            .with_writer(writer)
            .with_ansi(ansi && format == LogFormat::Plain)
            .event_format(logging::Output::new(format)),
    )
}

/// Default is disabled: boundary creation performs no allocation, lookup,
/// clock read or thread creation. Host wiring must choose it for no endpoint.
#[cfg(feature = "otel")]
#[derive(Clone, Default)]
pub struct Telemetry {
    recorder: Option<Recorder>,
}
#[cfg(feature = "otel")]
impl Telemetry {
    /// Call only after an authorized exporter has been started.
    pub fn new(recorder: Recorder) -> Self {
        Self {
            recorder: Some(recorder),
        }
    }
    pub fn is_enabled(&self) -> bool {
        self.recorder.is_some()
    }

    /// Capture only this host's installed typed exporter layer. Backend pools
    /// keep this handle across driver threads without inheriting request state.
    /// No exporter ownership, new global state or generic tracing fields enter it.
    pub fn from_current_subscriber() -> Self {
        tracing::dispatcher::get_default(|dispatch| Self {
            recorder: dispatch
                .downcast_ref::<ExportLayer>()
                .map(|layer| layer.0.clone()),
        })
    }

    /// A completed checkout duration with a fixed backend label and no span.
    pub fn pool_wait(&self, database: Database, duration: Duration) {
        if let Some(recorder) = &self.recorder {
            recorder.pool_wait(database, duration);
        }
    }

    /// Existing INFO-level fmt output, with trace/span IDs prefixed only when
    /// an event belongs to a typed boundary. Hermit callers select ansi=false.
    /// The fmt constructor reads NO_COLOR before the explicit ANSI override.
    /// No endpoint/auth settings, global installation or worker start here.
    pub fn subscriber<W>(&self, writer: W, ansi: bool) -> impl Subscriber + Send + Sync
    where
        W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
    {
        self.subscriber_with_format(writer, ansi, LogFormat::Plain)
    }

    /// Select the log formatter without enabling export or manufacturing IDs.
    pub fn subscriber_with_format<W>(
        &self,
        writer: W,
        ansi: bool,
        format: LogFormat,
    ) -> impl Subscriber + Send + Sync
    where
        W: for<'a> MakeWriter<'a> + Send + Sync + 'static,
    {
        Registry::default()
            .with(LevelFilter::INFO)
            .with(self.recorder.clone().map(ExportLayer))
            .with(
                log_fmt::layer()
                    .with_writer(writer)
                    .with_ansi(ansi && format == LogFormat::Plain)
                    .event_format(logging::Output::new(format)),
            )
    }

    /// The caller supplies already-validated context and bounded protocol
    /// operation types. No arbitrary field map or raw request text is accepted.
    pub fn boundary(&self, context: Context, operation: Operation) -> Boundary {
        if !self.is_enabled() {
            return Boundary {
                span: tracing::Span::none(),
            };
        }
        let span = tracing::info_span!(target: "punk::telemetry", "punk.operation");
        with_registry_span(&span, |registered| {
            registered.extensions_mut().insert(Pending {
                context,
                operation,
                failure: None,
                start_ns: unix_ns(),
                started: Instant::now(),
                end_ns: None,
            });
        });
        Boundary { span }
    }

    /// Nearest typed boundary in the current tracing scope, including through
    /// unrelated library spans. Explicit propagation uses the returned Context;
    /// a host must still generate a fresh ID for each child operation.
    pub fn current_context(&self) -> Option<Context> {
        if !self.is_enabled() {
            return None;
        }
        with_registry_span(&tracing::Span::current(), |registered| {
            registered.scope().find_map(|span| {
                span.extensions()
                    .get::<Pending>()
                    .map(|pending| pending.context)
            })
        })
        .flatten()
    }
}

/// Keep this guard alive through the operation, enter span() while executing
/// it, and call finish with the final bounded status/failure. Cloning the tracing
/// span across tasks delays export until its final reference closes; finish
/// fixes the end timestamp so such references do not inflate duration.
#[cfg(feature = "otel")]
#[must_use = "keep the boundary alive through its operation, then finish it"]
pub struct Boundary {
    span: tracing::Span,
}
#[cfg(feature = "otel")]
impl Boundary {
    pub fn span(&self) -> &tracing::Span {
        &self.span
    }

    pub fn finish(self, operation: Operation, failure: Option<Failure>) {
        with_registry_span(&self.span, |registered| {
            if let Some(pending) = registered.extensions_mut().get_mut::<Pending>() {
                pending.operation = operation;
                pending.failure = failure;
                pending.end_ns = Some(pending.end_time());
            }
        });
    }
}

#[cfg(feature = "otel")]
struct Pending {
    context: Context,
    operation: Operation,
    failure: Option<Failure>,
    start_ns: u64,
    started: Instant,
    end_ns: Option<u64>,
}
#[cfg(feature = "otel")]
impl Pending {
    fn end_time(&self) -> u64 {
        self.start_ns
            .saturating_add(self.started.elapsed().as_nanos().min(u64::MAX as u128) as u64)
    }
}

#[cfg(feature = "otel")]
fn unix_ns() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|t| t.as_nanos().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

#[cfg(feature = "otel")]
fn with_registry_span<T>(
    span: &tracing::Span,
    f: impl FnOnce(tracing_subscriber::registry::SpanRef<'_, Registry>) -> T,
) -> Option<T> {
    span.with_subscriber(|(id, dispatch)| {
        let registry = dispatch.downcast_ref::<Registry>()?;
        registry.span(id).map(f)
    })
    .flatten()
}

#[cfg(feature = "otel")]
struct ExportLayer(Recorder);
#[cfg(feature = "otel")]
impl<S> Layer<S> for ExportLayer
where
    S: Subscriber + for<'a> LookupSpan<'a>,
{
    fn on_close(&self, id: Id, ctx: LayerContext<'_, S>) {
        let Some(registered) = ctx.span(&id) else {
            return;
        };
        // Remove once, release the registry lock, then enqueue without waiting
        // for the exporter. Unrelated tracing spans/events have no Pending.
        let pending = registered.extensions_mut().remove::<Pending>();
        if let Some(pending) = pending {
            if !pending.context.current().sampled {
                return;
            }
            let end_ns = pending.end_ns.unwrap_or_else(|| pending.end_time());
            let failure = pending.failure.or_else(|| {
                (pending.end_ns.is_none() && std::thread::panicking()).then_some(Failure::Trap)
            });
            if let Ok(span) = Span::new(
                pending.context,
                pending.operation,
                pending.start_ns,
                end_ns,
                failure,
            ) {
                self.0.span(span);
            }
        }
    }
}

pub(crate) struct Correlated(format::Format);
impl<S, N> FormatEvent<S, N> for Correlated
where
    S: Subscriber + for<'a> LookupSpan<'a>,
    N: for<'a> FormatFields<'a> + 'static,
{
    fn format_event(
        &self,
        ctx: &FmtContext<'_, S, N>,
        writer: format::Writer<'_>,
        event: &Event<'_>,
    ) -> fmt::Result {
        #[cfg(feature = "otel")]
        let mut writer = writer;
        // event_scope honors explicit parents (including parent: None) and
        // contextual events. Never recover IDs from event or span fields.
        #[cfg(feature = "otel")]
        if let Some(context) = ctx.event_scope().and_then(|mut scope| {
            scope.find_map(|span| {
                span.extensions()
                    .get::<Pending>()
                    .map(|p| p.context.current())
            })
        }) {
            write!(
                writer,
                "trace_id={} span_id={} ",
                context.trace_id, context.span_id
            )?;
        }
        self.0.format_event(ctx, writer, event)
    }
}

#[cfg(all(test, feature = "otel"))]
mod tests;
