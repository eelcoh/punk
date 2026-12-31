use super::*;
use crate::capabilities::Json;
use punk_server_telemetry_tracing::Telemetry;
use std::{
    io::{self, Write},
    sync::{Arc, Mutex},
};
use tracing_subscriber::fmt::MakeWriter;

#[derive(Clone, Default)]
struct Logs(Arc<Mutex<Vec<u8>>>);
impl<'a> MakeWriter<'a> for Logs {
    type Writer = Self;
    fn make_writer(&'a self) -> Self {
        self.clone()
    }
}
impl Write for Logs {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
impl Logs {
    fn text(&self) -> String {
        String::from_utf8(self.0.lock().unwrap().clone()).unwrap()
    }
}
fn text<'a>(json: &'a Json, field: &str) -> &'a str {
    match json.get(field).unwrap() {
        Json::String(value) => value,
        other => panic!("expected text in {field}, got {other:?}"),
    }
}

#[test]
fn json_lines_preserve_messages_and_sanitization_without_ansi_or_forged_context() {
    let logs = Logs::default();
    let telemetry = Telemetry::default();
    tracing::subscriber::with_default(
        telemetry.subscriber_with_format(logs.clone(), true, LogFormat::Json),
        || {
            let unrelated =
                tracing::info_span!("untrusted", path = "/users/private", trace_id = "forged");
            unrelated.in_scope(|| {
                tracing::info!(
                    trace_id = "forged",
                    "startup \"quoted\" \\ unicode: café\nnew line\r\t\u{1b}"
                );
                tracing::warn!("lockdown incomplete");
                tracing::error!("{}", ambit_roc_abi::sanitize_log("forged\nline\u{1b}[31m"));
            });
        },
    );
    let output = logs.text();
    assert!(!output.contains('\u{1b}'));
    let lines: Vec<Json> = output
        .lines()
        .map(|line| Json::parse(line).unwrap())
        .collect();
    assert_eq!(lines.len(), 3);
    for (line, severity) in lines.iter().zip(["INFO", "WARNING", "ERROR"]) {
        assert_eq!(text(line, "severity"), severity);
        let time = text(line, "time");
        assert_eq!(&time[4..5], "-");
        assert_eq!(&time[10..11], "T");
        assert!(time.ends_with('Z'));
        assert!(line.get("logging.googleapis.com/trace").is_none());
        assert!(line.get("trace_id").is_none());
    }
    assert_eq!(
        text(&lines[0], "message"),
        "startup \"quoted\" \\ unicode: café\nnew line\r\t\u{1b}"
    );
    assert!(!output.contains("/users/private"));
    let sanitized = text(&lines[2], "message");
    let plain = Logs::default();
    tracing::subscriber::with_default(telemetry.subscriber(plain.clone(), false), || {
        tracing::error!("{}", ambit_roc_abi::sanitize_log("forged\nline\u{1b}[31m"));
    });
    assert!(plain.text().contains(sanitized));
    assert_eq!(plain.text().lines().count(), 1);
    assert!(!plain.text().contains('\u{1b}'));
    assert!(validate_app_settings(&["LOG_FORMAT"]).is_err());
    assert!(validate_app_settings(&["APP_SETTING"]).is_ok());
}

#[test]
fn settings_redaction_is_identical_in_both_formats() {
    let settings = crate::Settings::new().set("API_KEY", "private-api-key-do-not-log");
    for format in [LogFormat::Plain, LogFormat::Json] {
        let logs = Logs::default();
        tracing::subscriber::with_default(
            Telemetry::default().subscriber_with_format(logs.clone(), false, format),
            || tracing::info!(?settings, "settings loaded"),
        );
        assert!(logs.text().contains("API_KEY"));
        assert!(!logs.text().contains("private-api-key-do-not-log"));
        assert!(!logs.text().contains('\u{1b}'));
        if format == LogFormat::Json {
            Json::parse(logs.text().trim()).unwrap();
        }
    }
}

#[test]
fn json_context_comes_from_typed_boundaries_and_honors_explicit_parents() {
    use punk_server_telemetry::{
        Context, Method, Operation, ParentMode, ServiceName, SpanId, StatusCode, TraceId,
        TraceParent,
    };
    use punk_server_telemetry_runtime::{Exporter, SendFailed, Shutdown, Signal, Transport};
    struct Sink;
    impl Transport for Sink {
        fn send(&mut self, _: Signal, _: &str, _: std::time::Instant) -> Result<(), SendFailed> {
            Ok(())
        }
    }
    let (recorder, exporter) =
        Exporter::start(ServiceName::new("json-test").unwrap(), Sink).unwrap();
    let telemetry = Telemetry::new(recorder);
    let logs = Logs::default();
    tracing::subscriber::with_default(
        telemetry.subscriber_with_format(logs.clone(), false, LogFormat::Json),
        || {
            let context = Context::request(
                TraceParent {
                    trace_id: TraceId::from_bytes([0x11; 16]).unwrap(),
                    span_id: SpanId::from_bytes([0x22; 8]).unwrap(),
                    sampled: false,
                },
                None,
                ParentMode::Continue,
            );
            let op = Operation::HttpServer {
                method: Method::Get,
                status: StatusCode::new(200).unwrap(),
            };
            let root = telemetry.boundary(context, op.clone());
            root.span().in_scope(|| {
                tracing::info!(trace_id = "forged", "inside unsampled");
                tracing::info!(parent: None, "explicit none");
            });
            root.finish(op, None);
            tracing::info!("outside");
        },
    );
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let output = logs.text();
    let lines: Vec<Json> = output
        .lines()
        .map(|line| Json::parse(line).unwrap())
        .collect();
    assert_eq!(lines.len(), 3);
    assert_eq!(
        text(&lines[0], "logging.googleapis.com/trace"),
        "11111111111111111111111111111111"
    );
    assert_eq!(
        text(&lines[0], "logging.googleapis.com/spanId"),
        "2222222222222222"
    );
    assert_eq!(
        lines[0].get("logging.googleapis.com/trace_sampled"),
        Some(&Json::Bool(false))
    );
    for line in &lines[1..] {
        assert!(line.get("logging.googleapis.com/trace").is_none());
    }
}
