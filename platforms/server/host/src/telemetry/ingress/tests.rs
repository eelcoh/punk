use super::*;
use crate::capabilities::Json;
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Signal, Transport};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::{Duration, SystemTime};

#[derive(Clone, Default)]
struct Caps {
    calls: Arc<AtomicUsize>,
    zero: bool,
}
impl Random for Caps {
    fn fill(&self, out: &mut [u8]) {
        let n = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        out.fill(if self.zero { 0 } else { n as u8 });
    }
}
impl ambit_caps::Clock for Caps {
    fn now(&self) -> SystemTime {
        SystemTime::UNIX_EPOCH
    }
    fn elapsed(&self) -> Duration {
        Duration::ZERO
    }
}
impl ambit_caps::Kv for Caps {
    fn get(&self, _: &[u8]) -> Result<Option<Vec<u8>>, ambit_caps::KvError> {
        unreachable!()
    }
    fn put(&self, _: &[u8], _: &[u8]) -> Result<(), ambit_caps::KvError> {
        unreachable!()
    }
    fn delete(&self, _: &[u8]) -> Result<(), ambit_caps::KvError> {
        unreachable!()
    }
    fn scan(&self, _: &[u8]) -> Result<Vec<(Vec<u8>, Vec<u8>)>, ambit_caps::KvError> {
        unreachable!()
    }
}
struct Capture(Arc<Mutex<Vec<(Signal, String)>>>);
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, _: Instant) -> Result<(), SendFailed> {
        self.0.lock().unwrap().push((signal, json.to_owned()));
        Ok(())
    }
}
fn collect(mode: ParentMode, f: impl FnOnce(&Runtime)) -> Vec<(Signal, String)> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("ingress-test").unwrap(),
        Capture(sent.clone()),
    )
    .unwrap();
    let runtime = Runtime {
        telemetry: Telemetry::new(recorder.clone()),
        recorder,
        exporter: Some(exporter),
        parent_mode: mode,
    };
    let subscriber = runtime.telemetry().subscriber(std::io::sink, false);
    tracing::subscriber::with_default(subscriber, || f(&runtime));
    assert_eq!(runtime.shutdown(), super::super::Shutdown::Completed);
    Arc::try_unwrap(sent).unwrap().into_inner().unwrap()
}
fn request() -> Request {
    ambit_server::http::Request::builder()
        .method("PRIVATE-METHOD")
        .uri("/users/private@example.test?token=private-query")
        .header(
            "traceparent",
            "00-abababababababababababababababab-cdcdcdcdcdcdcdcd-01",
        )
        .header("authorization", "private-auth")
        .header("cookie", "private-cookie")
        .header("baggage", "private-baggage")
        .header("tracestate", "private-state")
        .body(b"private-body".to_vec())
        .unwrap()
}
fn payload(sent: &[(Signal, String)], signal: Signal) -> String {
    sent.iter()
        .filter(|(s, _)| *s == signal)
        .map(|(_, j)| j.as_str())
        .collect()
}
fn first<'a>(node: &'a Json, field: &str) -> &'a Json {
    let Json::Array(values) = node.get(field).unwrap() else {
        panic!("expected array")
    };
    &values[0]
}
fn span(sent: &[(Signal, String)]) -> Json {
    let root = Json::parse(&payload(sent, Signal::Traces)).unwrap();
    first(first(first(&root, "resourceSpans"), "scopeSpans"), "spans").clone()
}
fn find_metric<'a>(node: &'a Json, name: &str) -> Option<&'a Json> {
    if node.get("name") == Some(&Json::String(name.into())) {
        return Some(node);
    }
    match node {
        Json::Array(items) => items.iter().find_map(|v| find_metric(v, name)),
        Json::Object(items) => items.iter().find_map(|(_, v)| find_metric(v, name)),
        _ => None,
    }
}
fn counter(sent: &[(Signal, String)], name: &str) -> u64 {
    let root = Json::parse(&payload(sent, Signal::Metrics)).unwrap();
    let Some(metric) = find_metric(&root, name) else {
        return 0;
    };
    let Json::Array(points) = metric.get("sum").unwrap().get("dataPoints").unwrap() else {
        panic!("points")
    };
    points
        .iter()
        .map(|p| {
            let Json::String(v) = p.get("asInt").unwrap() else {
                panic!("integer")
            };
            v.parse::<u64>().unwrap()
        })
        .sum()
}

#[test]
fn disabled_never_uses_random_or_parses_untrusted_context() {
    let caps = Caps::default();
    assert!(Ingress::default().begin(&request(), &caps).is_none());
    assert_eq!(caps.calls.load(Ordering::SeqCst), 0);
}

#[test]
fn link_mode_keeps_fresh_ids_and_does_not_export_request_data() {
    let sent = collect(ParentMode::Link, |runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let scope = ingress.begin(&request(), &caps).unwrap();
        let current = runtime.telemetry().current_context().unwrap().current();
        assert_eq!(current.trace_id.to_string(), "01".repeat(16));
        assert_eq!(current.span_id.to_string(), "02".repeat(8));
        scope.finish(201, None);
        assert!(runtime.telemetry().current_context().is_none());
    });
    let value = span(&sent);
    assert_eq!(value.get("traceId"), Some(&Json::String("01".repeat(16))));
    assert_eq!(
        first(&value, "links").get("traceId"),
        Some(&Json::String("ab".repeat(16)))
    );
    let all = sent.iter().map(|(_, s)| s.as_str()).collect::<String>();
    for private in [
        "private@example.test",
        "private-query",
        "private-auth",
        "private-cookie",
        "private-baggage",
        "private-state",
        "private-body",
        "PRIVATE-METHOD",
    ] {
        assert!(!all.contains(private), "leaked {private}");
    }
    assert!(all.contains("_OTHER"));
    assert!(all.contains("UNMATCHED"));
    assert_eq!(counter(&sent, "punk.http.requests"), 1);
}

#[test]
fn continue_mode_adopts_only_remote_trace_and_parent_and_keeps_fresh_span() {
    let sent = collect(ParentMode::Continue, |runtime| {
        Ingress::new(runtime)
            .begin(&request(), &Caps::default())
            .unwrap()
            .finish(204, None);
    });
    let value = span(&sent);
    assert_eq!(value.get("traceId"), Some(&Json::String("ab".repeat(16))));
    assert_eq!(value.get("spanId"), Some(&Json::String("02".repeat(8))));
    assert_eq!(
        value.get("parentSpanId"),
        Some(&Json::String("cd".repeat(8)))
    );
}

#[test]
fn malformed_duplicate_and_oversized_parents_are_counted_once_per_request() {
    let sent = collect(ParentMode::Continue, |runtime| {
        for kind in 0..3 {
            let mut req = request();
            match kind {
                0 => {
                    req.headers_mut()
                        .insert("traceparent", "private-invalid".parse().unwrap());
                }
                1 => {
                    req.headers_mut()
                        .append("traceparent", "private-second".parse().unwrap());
                }
                _ => {
                    req.headers_mut()
                        .insert("traceparent", "f".repeat(4096).parse().unwrap());
                }
            }
            Ingress::new(runtime)
                .begin(&req, &Caps::default())
                .unwrap()
                .finish(200, None);
        }
    });
    assert_eq!(counter(&sent, "punk.telemetry.invalid_traceparents"), 3);
    assert_eq!(counter(&sent, "punk.http.requests"), 3);
    assert!(!payload(&sent, Signal::Traces).contains("private-invalid"));
}

#[test]
fn trap_categories_are_fixed_and_plain_500_is_not_a_roc_trap() {
    use ambit_roc_abi::request::Trap;
    let sent = collect(ParentMode::Link, |runtime| {
        for trap in [
            Trap::Crashed("private-error".into()),
            Trap::Timeout(Duration::from_secs(2)),
            Trap::MemoryLimit(131073),
        ] {
            let failure = trap_failure(&trap);
            let code = if matches!(failure, Failure::Timeout) {
                504
            } else {
                500
            };
            Ingress::new(runtime)
                .begin(&request(), &Caps::default())
                .unwrap()
                .finish(code, Some(failure));
        }
        Ingress::new(runtime)
            .begin(&request(), &Caps::default())
            .unwrap()
            .finish(500, None);
    });
    assert_eq!(counter(&sent, "punk.request.traps"), 1);
    assert_eq!(counter(&sent, "punk.request.timeouts"), 1);
    assert_eq!(counter(&sent, "punk.request.memory_limit_hits"), 1);
    assert_eq!(counter(&sent, "punk.http.requests"), 4);
    assert!(!payload(&sent, Signal::Traces).contains("private-error"));
    assert_eq!(trap_failure(&Trap::StackOverflow), Failure::Trap);
    assert_eq!(
        trap_failure(&Trap::StackSetup("private-stack")),
        Failure::Trap
    );
}

#[test]
fn broken_entropy_is_bounded_and_still_records_response_metrics() {
    let caps = Caps {
        zero: true,
        ..Caps::default()
    };
    let sent = collect(ParentMode::Link, |runtime| {
        Ingress::new(runtime)
            .begin(&request(), &caps)
            .unwrap()
            .finish(200, None);
    });
    assert_eq!(caps.calls.load(Ordering::SeqCst), 8);
    assert!(payload(&sent, Signal::Traces).is_empty());
    assert_eq!(counter(&sent, "punk.http.requests"), 1);
}

#[test]
fn real_app_probes_are_excluded_but_body_rejection_is_instrumented() {
    use crate::{App, Handler, Limits, Settings};
    let sent = collect(ParentMode::Link, |runtime| {
        let caps = Caps::default();
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_limits(Limits {
                request_body: Some(1),
                ..Limits::default()
            })
            .with_telemetry(runtime);
        for path in ["/livez", "/readyz"] {
            let req = ambit_server::http::Request::builder()
                .uri(path)
                .body(vec![])
                .unwrap();
            assert_eq!(app.handle(req).status().as_u16(), 200);
        }
        assert_eq!(caps.calls.load(Ordering::SeqCst), 0);
        let req = ambit_server::http::Request::builder()
            .uri("/users/private@example.test")
            .body(b"private-body".to_vec())
            .unwrap();
        assert_eq!(app.handle(req).status().as_u16(), 413);
        assert_eq!(caps.calls.load(Ordering::SeqCst), 2);
    });
    assert_eq!(counter(&sent, "punk.http.requests"), 1);
    let traces = payload(&sent, Signal::Traces);
    let root = Json::parse(&traces).unwrap();
    let Json::Array(spans) = first(first(&root, "resourceSpans"), "scopeSpans")
        .get("spans")
        .unwrap()
    else {
        panic!("spans")
    };
    assert_eq!(spans.len(), 1);
    assert!(traces.contains("413"));
    assert!(!traces.contains("private@example.test"));
    assert!(!traces.contains("private-body"));
}

#[test]
fn custom_health_paths_emit_neither_spans_nor_red_metrics() {
    use crate::{App, Handler, Settings};
    let sent = collect(ParentMode::Link, |runtime| {
        let caps = Caps::default();
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_capabilities_json(r#"{"server":{"liveness":"/alive","readiness":"/ready"}}"#)
            .unwrap()
            .with_telemetry(runtime);
        for path in ["/alive", "/ready"] {
            let req = ambit_server::http::Request::builder()
                .uri(path)
                .header("traceparent", "invalid")
                .body(vec![])
                .unwrap();
            assert_eq!(app.handle(req).status().as_u16(), 200);
        }
        assert_eq!(caps.calls.load(Ordering::SeqCst), 0);
    });
    assert!(payload(&sent, Signal::Traces).is_empty());
    assert_eq!(counter(&sent, "punk.http.requests"), 0);
    let root = Json::parse(&payload(&sent, Signal::Metrics)).unwrap();
    for (name, kind) in [
        ("punk.http.requests", "sum"),
        ("punk.http.errors", "sum"),
        ("punk.http.duration_ms", "histogram"),
    ] {
        let metric = find_metric(&root, name).unwrap();
        assert_eq!(
            metric.get(kind).unwrap().get("dataPoints"),
            Some(&Json::Array(vec![]))
        );
    }
}

#[test]
fn each_request_gets_fresh_local_ids_and_abandoned_scope_restores_context() {
    let sent = collect(ParentMode::Link, |runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let first = ingress.begin(&request(), &caps).unwrap();
        let id1 = runtime.telemetry().current_context().unwrap().current();
        first.finish(200, None);
        let second = ingress.begin(&request(), &caps).unwrap();
        let id2 = runtime.telemetry().current_context().unwrap().current();
        assert_ne!(id1.trace_id, id2.trace_id);
        assert_ne!(id1.span_id, id2.span_id);
        drop(second);
        assert!(runtime.telemetry().current_context().is_none());
    });
    assert_eq!(counter(&sent, "punk.http.requests"), 2);
    assert_eq!(counter(&sent, "punk.request.traps"), 0);
    assert!(payload(&sent, Signal::Traces).contains("\"error.type\""));
}

#[test]
fn disabled_runtime_keeps_real_app_request_path_without_random_draws() {
    use crate::{App, Handler, Limits, Settings};
    let runtime = Runtime {
        telemetry: Telemetry::default(),
        recorder: Recorder::default(),
        exporter: None,
        parent_mode: ParentMode::Link,
    };
    let caps = Caps::default();
    let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
        .unwrap()
        .with_limits(Limits {
            request_body: Some(1),
            ..Limits::default()
        })
        .with_telemetry(&runtime);
    assert_eq!(app.handle(request()).status().as_u16(), 413);
    assert_eq!(caps.calls.load(Ordering::SeqCst), 0);
}

#[test]
fn nonstandard_status_is_bounded_in_telemetry_without_counting_a_roc_trap() {
    struct StatusDigits;
    impl Random for StatusDigits {
        fn fill(&self, out: &mut [u8]) {
            // Deliberately put "799" in the IDs: unrelated wire fields must
            // not be mistaken for the exported response status.
            out.fill(0x99);
            out[0] = 0x79;
        }
    }
    let sent = collect(ParentMode::Link, |runtime| {
        Ingress::new(runtime)
            .begin(&request(), &StatusDigits)
            .unwrap()
            .finish(799, None);
    });
    assert_eq!(counter(&sent, "punk.http.requests"), 1);
    assert_eq!(counter(&sent, "punk.request.traps"), 0);
    let exported = span(&sent);
    let Json::Array(attributes) = exported.get("attributes").unwrap() else {
        panic!("expected span attributes")
    };
    let status: Vec<_> = attributes
        .iter()
        .filter(|attr| attr.get("key") == Some(&Json::String("http.response.status_code".into())))
        .collect();
    assert_eq!(status.len(), 1);
    assert_eq!(
        status[0].get("value"),
        Some(&Json::Object(vec![(
            "intValue".into(),
            Json::String("500".into())
        )]))
    );
    assert!(attributes.iter().any(|attr| {
        attr.get("key") == Some(&Json::String("error.type".into()))
            && attr.get("value").and_then(|value| value.get("stringValue"))
                == Some(&Json::String("other".into()))
    }));
}
