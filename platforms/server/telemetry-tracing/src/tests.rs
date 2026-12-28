use super::*;
use punk_server_telemetry::{
    Database, DbOperation, Method, ParentMode, QueryId, ServiceName, SpanId, StatusCode, TraceId,
    TraceParent,
};
use punk_server_telemetry_runtime::{Exporter, SendFailed, Shutdown, Signal, Transport};
use std::{
    io::{self, Write},
    sync::{Arc, Barrier, Mutex},
    thread,
};

#[derive(Clone, Default)]
struct Logs(Arc<Mutex<Vec<u8>>>);
impl<'a> MakeWriter<'a> for Logs {
    type Writer = Self;
    fn make_writer(&'a self) -> Self::Writer {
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
#[derive(Clone, Default)]
struct Capture(Arc<Mutex<Vec<String>>>);
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, _: Instant) -> Result<(), SendFailed> {
        if signal == Signal::Traces {
            self.0.lock().unwrap().push(json.to_owned());
        }
        Ok(())
    }
}
impl Capture {
    fn text(&self) -> String {
        self.0.lock().unwrap().join("\n")
    }
}
fn context(trace: u8, span: u8, sampled: bool) -> Context {
    Context::request(
        TraceParent {
            trace_id: TraceId::from_bytes([trace; 16]).unwrap(),
            span_id: SpanId::from_bytes([span; 8]).unwrap(),
            sampled,
        },
        None,
        ParentMode::Link,
    )
}
fn request(status: u16) -> Operation {
    Operation::HttpServer {
        method: Method::Get,
        status: StatusCode::new(status).unwrap(),
    }
}
fn fixture() -> (Telemetry, Exporter, Capture, Logs) {
    let capture = Capture::default();
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("tracing-fixture").unwrap(),
        capture.clone(),
    )
    .unwrap();
    (Telemetry::new(recorder), exporter, capture, Logs::default())
}
#[test]
fn typed_request_and_query_export_once_and_correlate_logs_without_generic_fields() {
    let (telemetry, exporter, capture, logs) = fixture();
    tracing::subscriber::with_default(telemetry.subscriber(logs.clone(), false), || {
        let root_ctx = context(0x11, 0x22, true);
        let root = telemetry.boundary(root_ctx, request(200));
        root.span().in_scope(|| {
            assert_eq!(telemetry.current_context(), Some(root_ctx));
            tracing::info!("sanitized request log");
            let query_ctx = root_ctx.child(SpanId::from_bytes([0x33; 8]).unwrap());
            let operation = Operation::Database {
                system: Database::Postgres,
                operation: DbOperation::Select,
                query_id: Some(QueryId([0x44; 8])),
            };
            let query = telemetry.boundary(query_ctx, operation.clone());
            query.span().in_scope(|| {
                assert_eq!(telemetry.current_context(), Some(query_ctx));
                tracing::warn!("sanitized query log");
            });
            query.finish(operation, None);
            // Third-party instrumentation is never an OTLP input. Do not emit its fields as a log.
            let unrelated = tracing::info_span!(
                "thirdparty",
                path = "/users/alice@example.test",
                sql = "select private_value",
                authorization = "fixture-private-token",
                body = "private-body",
                trace_id = "forged",
                span_id = "forged"
            );
            unrelated.record("body", "replacement-private-body");
            drop(unrelated);
            assert_eq!(telemetry.current_context(), Some(root_ctx));
        });
        root.finish(request(201), None);
        assert_eq!(telemetry.current_context(), None);
        tracing::info!("outside request");
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let exported = capture.text();
    assert_eq!(exported.matches("\"spanId\":").count(), 2);
    assert!(exported.contains("\"parentSpanId\":\"2222222222222222\""));
    assert!(exported.contains("4444444444444444"));
    assert!(exported.contains("201"));
    for private in [
        "alice@example.test",
        "private_value",
        "private-token",
        "private-body",
        "thirdparty",
        "sanitized request log",
        "forged",
    ] {
        assert!(!exported.contains(private), "unexpected field {private}");
    }
    let text = logs.text();
    let request_line = text
        .lines()
        .find(|line| line.contains("sanitized request log"))
        .unwrap();
    assert!(
        request_line
            .starts_with("trace_id=11111111111111111111111111111111 span_id=2222222222222222 ")
    );
    assert!(request_line.contains("INFO"));
    let query_line = text
        .lines()
        .find(|line| line.contains("sanitized query log"))
        .unwrap();
    assert!(query_line.contains("span_id=3333333333333333"));
    assert!(
        !text
            .lines()
            .find(|line| line.contains("outside request"))
            .unwrap()
            .contains("trace_id=")
    );
}
#[test]
fn explicit_parents_and_unrelated_nested_spans_select_the_correct_log_context() {
    let (telemetry, exporter, _, logs) = fixture();
    tracing::subscriber::with_default(telemetry.subscriber(logs.clone(), false), || {
        let root = telemetry.boundary(context(1, 2, true), request(200));
        root.span().in_scope(|| {
            let child = telemetry.boundary(context(3, 4, true), request(200));
            child.span().in_scope(|| {
                tracing::info!(parent: root.span(), "explicit root");
                tracing::info!(parent: None, "explicit none");
                let other = tracing::info_span!("library-span");
                other.in_scope(|| {
                    tracing::info!("contextual child");
                    assert_eq!(telemetry.current_context(), Some(context(3, 4, true)));
                });
            });
            child.finish(request(200), None);
        });
        root.finish(request(200), None);
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let logs = logs.text();
    assert!(
        logs.lines()
            .find(|l| l.contains("explicit root"))
            .unwrap()
            .contains("span_id=0202020202020202")
    );
    assert!(
        !logs
            .lines()
            .find(|l| l.contains("explicit none"))
            .unwrap()
            .contains("trace_id=")
    );
    assert!(
        logs.lines()
            .find(|l| l.contains("contextual child"))
            .unwrap()
            .contains("span_id=0404040404040404")
    );
}
#[test]
fn concurrent_requests_do_not_mix_contexts_and_cloned_spans_close_once() {
    let (telemetry, exporter, capture, logs) = fixture();
    let dispatch = tracing::Dispatch::new(telemetry.subscriber(logs.clone(), false));
    let barrier = Arc::new(Barrier::new(2));
    thread::scope(|scope| {
        for (trace, span, message) in [(0x55, 0x66, "request A"), (0x77, 0x88, "request B")] {
            let telemetry = telemetry.clone();
            let dispatch = dispatch.clone();
            let barrier = Arc::clone(&barrier);
            scope.spawn(move || {
                tracing::dispatcher::with_default(&dispatch, || {
                    let boundary = telemetry.boundary(context(trace, span, true), request(200));
                    let retained = boundary.span().clone();
                    boundary.span().in_scope(|| {
                        barrier.wait();
                        tracing::info!(message);
                    });
                    boundary.finish(request(200), None);
                    retained.in_scope(|| tracing::info!(message));
                    drop(retained);
                    assert_eq!(telemetry.current_context(), None);
                })
            });
        }
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let logs = logs.text();
    assert_eq!(logs.lines().filter(|l| l.contains("request A")).count(), 2);
    assert_eq!(logs.lines().filter(|l| l.contains("request B")).count(), 2);
    for line in logs.lines().filter(|l| l.contains("request A")) {
        assert!(
            line.contains("trace_id=55555555555555555555555555555555 span_id=6666666666666666")
        );
        assert!(!line.contains("7777777777777777"));
    }
    for line in logs.lines().filter(|l| l.contains("request B")) {
        assert!(
            line.contains("trace_id=77777777777777777777777777777777 span_id=8888888888888888")
        );
        assert!(!line.contains("5555555555555555"));
    }
    assert_eq!(capture.text().matches("\"spanId\":").count(), 2);
}
#[test]
fn disabled_boundaries_leave_normal_fmt_logs_without_correlation_or_export_state() {
    let telemetry = Telemetry::default();
    let logs = Logs::default();
    assert!(!telemetry.is_enabled());
    tracing::subscriber::with_default(telemetry.subscriber(logs.clone(), false), || {
        let boundary = telemetry.boundary(context(1, 2, true), request(200));
        assert!(boundary.span().is_disabled());
        assert_eq!(telemetry.current_context(), None);
        tracing::debug!("filtered debug");
        tracing::info!("ordinary log");
        boundary.finish(request(200), None);
    });
    let text = logs.text();
    assert!(text.contains("INFO"));
    assert!(text.contains("ordinary log"));
    assert!(!text.contains("trace_id="));
    assert!(!text.contains("filtered debug"));
    assert!(!text.contains("\u{1b}["));
}
#[test]
fn unsampled_boundaries_correlate_logs_but_never_export_spans() {
    let (telemetry, exporter, capture, logs) = fixture();
    tracing::subscriber::with_default(telemetry.subscriber(logs.clone(), false), || {
        let boundary = telemetry.boundary(context(1, 2, false), request(200));
        boundary
            .span()
            .in_scope(|| tracing::info!("unsampled request"));
        boundary.finish(request(200), None);
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    assert!(capture.text().is_empty());
    assert!(logs.text().contains("span_id=0202020202020202"));
}
#[test]
fn unfinished_boundary_during_unwind_exports_a_fixed_trap_category() {
    let (telemetry, exporter, capture, logs) = fixture();
    tracing::subscriber::with_default(telemetry.subscriber(logs, false), || {
        let result = std::panic::catch_unwind(|| {
            let boundary = telemetry.boundary(context(1, 2, true), request(500));
            let _entered = boundary.span().enter();
            panic!("private panic text");
        });
        assert!(result.is_err());
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let text = capture.text();
    assert!(text.contains("trap"));
    assert!(!text.contains("private panic text"));
}

#[test]
fn a_finished_span_retained_until_a_later_unwind_does_not_become_a_trap() {
    let (telemetry, exporter, capture, logs) = fixture();
    tracing::subscriber::with_default(telemetry.subscriber(logs, false), || {
        let boundary = telemetry.boundary(context(1, 2, true), request(200));
        let retained = boundary.span().clone();
        boundary.finish(request(204), None);
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _retained = retained;
            panic!("later unrelated panic");
        }));
        assert!(result.is_err());
    });
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let text = capture.text();
    assert!(text.contains("204"));
    assert!(!text.contains("trap"));
    assert!(!text.contains("later unrelated panic"));
}
