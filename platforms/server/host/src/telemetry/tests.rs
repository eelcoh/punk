use super::*;
use crate::telemetry_config::{ALLOW_PRIVATE, ENDPOINT, HEADERS, PARENT_MODE, SETTING_NAMES};
use punk_server_telemetry::{Context, Method, Operation, SpanId, StatusCode, TraceId, TraceParent};
use punk_server_telemetry_runtime::{SendFailed, Signal};
use std::{
    io::{self, Write},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

const AUTH: &str = "fixture-private-auth-value";
const PATH: &str = "/users/private@example.test";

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
struct Capture {
    sent: Arc<Mutex<Vec<(Signal, String)>>>,
    dropped: Arc<AtomicUsize>,
}
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, deadline: Instant) -> Result<(), SendFailed> {
        assert!(Instant::now() < deadline);
        self.sent.lock().unwrap().push((signal, json.to_owned()));
        Ok(())
    }
}
impl Drop for Capture {
    fn drop(&mut self) {
        self.dropped.fetch_add(1, Ordering::SeqCst);
    }
}
fn config() -> Config {
    Config::from_sources(
        "host-fixture",
        |name| match name {
            ENDPOINT => Some(Ok("https://collector.example/private-endpoint".into())),
            PARENT_MODE => Some(Ok("continue".into())),
            ALLOW_PRIVATE => Some(Ok("false".into())),
            _ => None,
        },
        || Some(Ok(AUTH.into())),
    )
    .unwrap()
    .unwrap()
}

#[test]
fn disabled_skips_authorization_and_has_no_exporter_state() {
    let prepared = prepare::<Capture, ()>(None, &["API_KEY", "PORT"], |_, _, _| {
        panic!("a disabled endpoint must not construct a transport")
    })
    .unwrap();
    assert!(
        prepared
            .inspect_transport::<()>(|_| panic!("a disabled endpoint has no egress metadata"))
            .is_none()
    );
    let parts = prepared.parts();
    assert!(!parts.telemetry.is_enabled());
    assert!(parts.pending.is_none());
    assert_eq!(parts.parent_mode, ParentMode::Link);
    assert_eq!(parts.recorder.stats(), Default::default());
}

#[test]
fn host_setting_names_and_auth_are_disjoint_from_app_settings() {
    validate_app_settings(&["API_KEY", "DATABASE_URL", "PORT"]).unwrap();
    for key in SETTING_NAMES.iter().copied().chain([HEADERS]) {
        let error = prepare::<Capture, ()>(None, &["API_KEY", key], |_, _, _| {
            panic!("reserved settings must fail before authorization")
        })
        .err()
        .unwrap();
        assert_eq!(error, Error::ReservedSetting);
    }
}

#[test]
fn authorization_errors_discard_foreign_input_and_create_no_runtime() {
    let error = prepare::<Capture, String>(Some(config()), &[], |endpoint, headers, private| {
        assert_eq!(headers, AUTH);
        assert!(!private);
        Err(format!("raw foreign error: {endpoint} {headers}"))
    })
    .err()
    .unwrap();
    assert_eq!(error, Error::Authorization);
    let message = format!("{error} {error:?}");
    assert!(!message.contains(AUTH));
    assert!(!message.contains("private-endpoint"));
}

#[test]
fn installed_production_stack_exports_typed_boundaries_and_correlates_logs() {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let dropped = Arc::new(AtomicUsize::new(0));
    let logs = Logs::default();
    let prepared = prepare(Some(config()), &["API_KEY"], |_, _, _| {
        Ok::<_, ()>(Capture {
            sent: sent.clone(),
            dropped: dropped.clone(),
        })
    })
    .unwrap();
    assert!(sent.lock().unwrap().is_empty());
    // Same installation path and exact layer composition as install(stderr).
    let runtime = prepared.install_with(logs.clone(), false).unwrap();
    assert_eq!(runtime.parent_mode(), ParentMode::Continue);
    assert!(runtime.telemetry().is_enabled());
    let context = Context::request(
        TraceParent {
            trace_id: TraceId::from_bytes([0x11; 16]).unwrap(),
            span_id: SpanId::from_bytes([0x22; 8]).unwrap(),
            sampled: true,
        },
        None,
        punk_server_telemetry::ParentMode::Link,
    );
    let operation = Operation::HttpServer {
        method: Method::Get,
        status: StatusCode::new(200).unwrap(),
    };
    let boundary = runtime.telemetry().boundary(context, operation.clone());
    boundary.span().in_scope(|| {
        assert_eq!(runtime.telemetry().current_context(), Some(context));
        tracing::info!("sanitized host log");
        log::info!("sanitized legacy host log");
        // Arbitrary library span fields never become OTLP inputs. Do not log
        // these fields or enter this untyped span in the fmt event's scope.
        drop(tracing::info_span!("untyped", auth = AUTH, path = PATH));
    });
    boundary.finish(operation, None);
    runtime.recorder().request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::from_millis(3),
        None,
    );
    assert_eq!(runtime.shutdown(), Shutdown::Completed);
    assert_eq!(dropped.load(Ordering::SeqCst), 1);
    let records = sent.lock().unwrap();
    let traces = records
        .iter()
        .filter(|(s, _)| *s == Signal::Traces)
        .map(|(_, j)| j.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    assert_eq!(traces.matches("\"spanId\":\"2222222222222222\"").count(), 1);
    assert!(traces.contains("11111111111111111111111111111111"));
    assert!(records.iter().any(|(s, _)| *s == Signal::Metrics));
    let logs = String::from_utf8(logs.0.lock().unwrap().clone()).unwrap();
    assert!(logs.contains("trace_id=11111111111111111111111111111111 span_id=2222222222222222"));
    assert!(logs.contains("sanitized host log"));
    assert!(logs.contains("sanitized legacy host log"));
    assert_eq!(
        logs.matches("trace_id=11111111111111111111111111111111 span_id=2222222222222222")
            .count(),
        2
    );
    for raw in [AUTH, PATH, "private-endpoint"] {
        assert!(!logs.contains(raw));
        assert!(!records.iter().any(|(_, json)| json.contains(raw)));
    }
    drop(records);

    // If another logger already owns the global dispatch, fail before any
    // worker starts; its authorized transport is dropped synchronously.
    let failed_sent = Arc::new(Mutex::new(Vec::new()));
    let failed_drop = Arc::new(AtomicUsize::new(0));
    let error = prepare(Some(config()), &[], |_, _, _| {
        Ok::<_, ()>(Capture {
            sent: failed_sent.clone(),
            dropped: failed_drop.clone(),
        })
    })
    .unwrap()
    .install_with(Logs::default(), false)
    .err()
    .unwrap();
    assert_eq!(error, Error::Subscriber);
    assert_eq!(failed_drop.load(Ordering::SeqCst), 1);
    assert!(failed_sent.lock().unwrap().is_empty());
}

#[test]
fn deferred_owner_cancels_before_start_and_flushes_once_after_handoff() {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let dropped = Arc::new(AtomicUsize::new(0));
    let pending = || Installed {
        parts: prepare(Some(config()), &[], |_, _, _| {
            Ok::<_, ()>(Capture {
                sent: sent.clone(),
                dropped: dropped.clone(),
            })
        })
        .unwrap()
        .parts(),
    };
    let cancelled = Owner::default();
    let before = pending();
    assert!(sent.lock().unwrap().is_empty());
    assert_eq!(cancelled.shutdown(), Shutdown::Completed);
    assert!(matches!(
        cancelled.start(before, |_| panic!("cancelled binding")),
        Err(Error::Stopped)
    ));
    assert!(sent.lock().unwrap().is_empty());
    assert_eq!(dropped.load(Ordering::SeqCst), 1);

    let owner = Owner::default();
    let callback = owner.clone();
    let recorder = owner
        .start(pending(), |runtime| runtime.recorder().clone())
        .unwrap();
    assert_eq!(callback.shutdown(), Shutdown::Completed);
    assert!(!sent.lock().unwrap().is_empty());
    let count = sent.lock().unwrap().len();
    assert_eq!(owner.shutdown(), Shutdown::Completed);
    assert_eq!(sent.lock().unwrap().len(), count);
    assert_eq!(dropped.load(Ordering::SeqCst), 2);
    drop(recorder);
}
