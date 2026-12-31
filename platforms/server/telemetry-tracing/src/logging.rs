//! Line-oriented JSON logs; arbitrary tracing fields never become span context.
use super::*;
use tracing::field::{Field, Visit};
use tracing_subscriber::fmt::time::FormatTime;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LogFormat {
    #[default]
    Plain,
    Json,
}
impl LogFormat {
    pub fn parse(value: Option<&str>) -> Result<Self, &'static str> {
        match value {
            None | Some("plain") => Ok(Self::Plain),
            Some("json") => Ok(Self::Json),
            _ => Err("LOG_FORMAT must be plain or json"),
        }
    }
}

pub(crate) enum Output {
    Plain(Correlated),
    Json,
}
impl Output {
    pub(crate) fn new(format: LogFormat) -> Self {
        match format {
            LogFormat::Plain => Self::Plain(Correlated(format::format())),
            LogFormat::Json => Self::Json,
        }
    }
}

impl<S, N> FormatEvent<S, N> for Output
where
    S: Subscriber + for<'a> LookupSpan<'a>,
    N: for<'a> FormatFields<'a> + 'static,
{
    fn format_event(
        &self,
        ctx: &FmtContext<'_, S, N>,
        mut writer: format::Writer<'_>,
        event: &Event<'_>,
    ) -> fmt::Result {
        if let Self::Plain(plain) = self {
            return plain.format_event(ctx, writer, event);
        }
        let mut fields = Fields::default();
        event.record(&mut fields);
        write!(
            writer,
            "{{\"severity\":\"{}\",\"time\":\"",
            severity(event.metadata().level())
        )?;
        tracing_subscriber::fmt::time::SystemTime.format_time(&mut writer)?;
        writer.write_str("\",\"message\":")?;
        string(&mut writer, &fields.message)?;
        writer.write_str(",\"target\":")?;
        string(&mut writer, event.metadata().target())?;
        writer.write_str(",\"fields\":{")?;
        for (i, (key, value)) in fields.other.iter().enumerate() {
            if i != 0 {
                writer.write_char(',')?;
            }
            string(&mut writer, key)?;
            writer.write_char(':')?;
            string(&mut writer, value)?;
        }
        writer.write_char('}')?;
        // event_scope honors explicit parents and ignores forged event IDs.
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
                ",\"trace_id\":\"{}\",\"span_id\":\"{}\",\"logging.googleapis.com/trace\":\"{}\",\"logging.googleapis.com/spanId\":\"{}\",\"logging.googleapis.com/trace_sampled\":{}",
                context.trace_id,
                context.span_id,
                context.trace_id,
                context.span_id,
                context.sampled
            )?;
        }
        writer.write_str("}\n")
    }
}

fn severity(level: &tracing::Level) -> &'static str {
    match *level {
        tracing::Level::TRACE | tracing::Level::DEBUG => "DEBUG",
        tracing::Level::INFO => "INFO",
        tracing::Level::WARN => "WARNING",
        tracing::Level::ERROR => "ERROR",
    }
}

#[derive(Default)]
struct Fields {
    message: String,
    other: Vec<(String, String)>,
}
impl Fields {
    fn record(&mut self, field: &Field, value: String) {
        if field.name() == "message" {
            self.message = value;
        } else {
            self.other.push((field.name().into(), value));
        }
    }
}
impl Visit for Fields {
    fn record_str(&mut self, field: &Field, value: &str) {
        self.record(field, value.into());
    }
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        self.record(field, format!("{value:?}"));
    }
}

fn string(writer: &mut format::Writer<'_>, value: &str) -> fmt::Result {
    writer.write_char('"')?;
    for ch in value.chars() {
        match ch {
            '"' => writer.write_str("\\\"")?,
            '\\' => writer.write_str("\\\\")?,
            '\n' => writer.write_str("\\n")?,
            '\r' => writer.write_str("\\r")?,
            '\t' => writer.write_str("\\t")?,
            ch if ch <= '\u{1f}' => write!(writer, "\\u{:04x}", ch as u32)?,
            ch => writer.write_char(ch)?,
        }
    }
    writer.write_char('"')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deployment_format_and_cloud_severity_are_explicit() {
        assert_eq!(LogFormat::parse(None), Ok(LogFormat::Plain));
        assert_eq!(LogFormat::parse(Some("plain")), Ok(LogFormat::Plain));
        assert_eq!(LogFormat::parse(Some("json")), Ok(LogFormat::Json));
        for value in ["", "JSON", "private-token"] {
            assert_eq!(
                LogFormat::parse(Some(value)),
                Err("LOG_FORMAT must be plain or json")
            );
        }
        for (level, expected) in [
            (tracing::Level::TRACE, "DEBUG"),
            (tracing::Level::DEBUG, "DEBUG"),
            (tracing::Level::INFO, "INFO"),
            (tracing::Level::WARN, "WARNING"),
            (tracing::Level::ERROR, "ERROR"),
        ] {
            assert_eq!(severity(&level), expected);
        }
    }
}
