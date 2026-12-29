use super::super::{ParentMode, Runtime, Telemetry};
use super::*;
use crate::capabilities::Json;
use crate::{
    App, HttpClient, OutboundRequest, RocList, RocPair, RocSecretHeader, RocStr, Settings, with_app,
};
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Signal, Transport};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::{Duration, Instant, SystemTime};

#[derive(Clone, Default)]
struct Caps(Arc<AtomicUsize>);
impl Random for Caps {
    fn fill(&self, out: &mut [u8]) {
        out.fill((self.0.fetch_add(1, Ordering::SeqCst) + 1) as u8);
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
fn collect(f: impl FnOnce(&Runtime)) -> Vec<Json> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("outbound-test").unwrap(),
        Capture(sent.clone()),
    )
    .unwrap();
    let runtime = Runtime {
        telemetry: Telemetry::new(recorder.clone()),
        recorder,
        exporter: Some(exporter),
        parent_mode: ParentMode::Link,
    };
    tracing::subscriber::with_default(runtime.telemetry().subscriber(std::io::sink, false), || {
        f(&runtime)
    });
    assert_eq!(runtime.shutdown(), super::super::Shutdown::Completed);
    let mut spans = Vec::new();
    for (signal, json) in sent.lock().unwrap().iter() {
        if *signal != Signal::Traces {
            continue;
        }
        assert!(!json.contains("private"), "private input reached OTLP");
        let root = Json::parse(json).unwrap();
        fn array(node: &Json, name: &str) -> Vec<Json> {
            match node.get(name).unwrap() {
                Json::Array(values) => values.clone(),
                _ => panic!("array"),
            }
        }
        for resource in array(&root, "resourceSpans") {
            for scope in array(&resource, "scopeSpans") {
                spans.extend(array(&scope, "spans"));
            }
        }
    }
    spans
}

const MANIFEST: &str =
    r#"{"platform":"server","capabilities":{"http":{"allow":["https://api.test:8443"]}}}"#;
#[derive(Clone, Default)]
struct Client(Arc<Mutex<Vec<OutboundRequest>>>);
impl HttpClient for Client {
    fn send(&self, request: &OutboundRequest) -> Result<OutboundResponse, HttpError> {
        self.0.lock().unwrap().push(request.clone());
        match request.url.rsplit('/').next().unwrap() {
            "private-network" => Err(HttpError::new("network", "private-network-message")),
            "private-timeout" => Err(HttpError::new("timeout", "private-timeout-message")),
            "private-other" => Err(HttpError::new("private-code", "private-error")),
            tail => Ok(OutboundResponse {
                status: if tail == "private-fail" { 503 } else { 201 },
                headers: vec![],
                body: b"private-response".to_vec(),
            }),
        }
    }
    fn send_with_secrets<'a>(
        &self,
        request: &OutboundRequest,
        secrets: &[crate::http_client::SecretHeader],
        setting: &dyn Fn(&str) -> Option<&'a str>,
    ) -> Result<OutboundResponse, HttpError> {
        assert_eq!(secrets[0].name, "Authorization");
        assert_eq!(setting(&secrets[0].setting), Some("private-credential"));
        self.send(request)
    }
}
fn attr<'a>(span: &'a Json, key: &str, kind: &str) -> Option<&'a Json> {
    let Json::Array(attrs) = span.get("attributes").unwrap() else {
        panic!("attrs")
    };
    attrs
        .iter()
        .find(|a| a.get("key") == Some(&Json::String(key.into())))?
        .get("value")?
        .get(kind)
}
fn call(tail: &str, secret: Option<&str>) -> crate::RocHttpResult {
    let method = RocStr::new("POST");
    let url = RocStr::new(&format!("https://api.test:8443/{tail}"));
    let headers = RocList::from_vec(
        [
            ("TraceParent", "private-context"),
            ("TRACEPARENT", "private-duplicate"),
            ("TraceState", "private-state"),
            ("BAGGAGE", "private-baggage"),
            ("X-App", "private-header"),
        ]
        .map(|(a, b)| RocPair {
            first: RocStr::new(a),
            second: RocStr::new(b),
        })
        .into_iter()
        .collect(),
    );
    let body = RocList::from_bytes(b"private-body");
    match secret {
        None => crate::roc_http_send(method, url, headers, body),
        Some(name) => crate::roc_http_send_with_secrets(
            method,
            url,
            headers,
            body,
            RocList::from_vec(vec![RocSecretHeader {
                name: RocStr::new(name),
                prefix: RocStr::new("Bearer "),
                setting: RocStr::new("private-key"),
            }]),
        ),
    }
}

#[test]
fn hosted_calls_propagate_fresh_children_and_keep_inputs_out_of_otlp() {
    let client = Client::default();
    let spans = collect(|runtime| {
        let caps = Caps::default();
        let app = App::new(
            caps.clone(),
            caps.clone(),
            caps.clone(),
            Settings::new().set("private-key", "private-credential"),
        )
        .unwrap()
        .with_http_client(client.clone())
        .with_capabilities_json(MANIFEST)
        .unwrap()
        .with_telemetry(runtime);
        let request = app
            .telemetry
            .begin(
                &ambit_server::http::Request::builder()
                    .uri("/private-request")
                    .body(vec![])
                    .unwrap(),
                &caps,
            )
            .unwrap();
        let parent = runtime.telemetry().current_context().unwrap();
        with_app(&app, || {
            for (tail, secret, ok) in [
                ("private-ok?private-query", None, true),
                ("private-secret", Some("Authorization"), true),
                ("private-fail", None, true),
                ("private-network", None, false),
                ("private-timeout", None, false),
                ("private-other", None, false),
                ("private-reserved", Some("TraceParent"), false),
            ] {
                assert_eq!(call(tail, secret).ok, ok);
                assert_eq!(runtime.telemetry().current_context(), Some(parent));
            }
        });
        request.finish(200, None);
        assert_eq!(caps.0.load(Ordering::SeqCst), 9);
    });
    let root = spans
        .iter()
        .find(|s| s.get("name") == Some(&Json::String("HTTP request".into())))
        .unwrap();
    let children: Vec<_> = spans
        .iter()
        .filter(|s| s.get("name") == Some(&Json::String("HTTP client".into())))
        .collect();
    assert_eq!(children.len(), 7);
    let mut ids = std::collections::HashSet::new();
    for child in &children {
        assert_eq!(child.get("traceId"), root.get("traceId"));
        assert_eq!(child.get("parentSpanId"), root.get("spanId"));
        assert_ne!(child.get("spanId"), root.get("spanId"));
        assert!(ids.insert(format!("{:?}", child.get("spanId").unwrap())));
        assert_eq!(
            attr(child, "server.address", "stringValue"),
            Some(&Json::String("api.test".into()))
        );
        assert_eq!(
            attr(child, "server.port", "intValue"),
            Some(&Json::String("8443".into()))
        );
    }
    let sent = client.0.lock().unwrap();
    assert_eq!(sent.len(), 6);
    for (request, child) in sent.iter().zip(&children) {
        let headers: Vec<_> = request
            .headers
            .iter()
            .filter(|(k, _)| crate::http_client::is_trace_header(k))
            .collect();
        assert_eq!(headers.len(), 1);
        assert_eq!(headers[0].0, "traceparent");
        let parsed = punk_server_telemetry::TraceParent::parse(&headers[0].1).unwrap();
        assert_eq!(
            child.get("traceId"),
            Some(&Json::String(parsed.trace_id.to_string()))
        );
        assert_eq!(
            child.get("spanId"),
            Some(&Json::String(parsed.span_id.to_string()))
        );
        assert!(
            request
                .headers
                .contains(&("X-App".into(), "private-header".into()))
        );
        assert_eq!(request.body, b"private-body");
    }
    let failures: Vec<_> = children
        .iter()
        .filter_map(|s| attr(s, "error.type", "stringValue"))
        .collect();
    assert_eq!(failures.len(), 5);
    assert!(failures.contains(&&Json::String("network".into())));
    assert!(failures.contains(&&Json::String("timeout".into())));
    assert_eq!(
        children
            .iter()
            .filter(|s| attr(s, "http.response.status_code", "intValue").is_some())
            .count(),
        3
    );
}

#[test]
fn disabled_outside_request_and_unapproved_origins_do_not_draw_ids_or_propagate() {
    let client = Client::default();
    let caps = Caps::default();
    let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
        .unwrap()
        .with_http_client(client.clone())
        .with_capabilities_json(MANIFEST)
        .unwrap();
    with_app(&app, || {
        assert!(call("private-ok", None).ok);
    });
    assert_eq!(caps.0.load(Ordering::SeqCst), 0);
    assert!(
        client.0.lock().unwrap()[0]
            .headers
            .iter()
            .all(|(k, _)| !crate::http_client::is_trace_header(k))
    );
    let spans = collect(|runtime| {
        let app = app.with_telemetry(runtime);
        with_app(&app, || {
            assert!(call("private-ok", None).ok);
        });
        assert_eq!(caps.0.load(Ordering::SeqCst), 0);
        let request = app
            .telemetry
            .begin(&ambit_server::http::Request::new(vec![]), &caps)
            .unwrap();
        assert!(
            begin(
                &app.telemetry,
                &caps,
                Some(MANIFEST),
                "GET",
                "https://private-not-allowed.test/path"
            )
            .is_none()
        );
        assert!(
            begin(
                &app.telemetry,
                &caps,
                Some(MANIFEST),
                "GET",
                "private-malformed"
            )
            .is_none()
        );
        assert_eq!(caps.0.load(Ordering::SeqCst), 2);
        request.finish(200, None);
    });
    assert_eq!(spans.len(), 1);
}

#[test]
fn broken_entropy_is_bounded_and_invalid_response_status_is_not_exported() {
    struct Broken {
        calls: AtomicUsize,
        byte: u8,
    }
    impl Random for Broken {
        fn fill(&self, out: &mut [u8]) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            out.fill(self.byte);
        }
    }
    let spans = collect(|runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let request = ingress
            .begin(&ambit_server::http::Request::new(vec![]), &caps)
            .unwrap();
        let parent = runtime.telemetry().current_context();
        for byte in [0, 2] {
            let broken = Broken {
                calls: AtomicUsize::new(0),
                byte,
            };
            assert!(
                begin(
                    &ingress,
                    &broken,
                    Some(MANIFEST),
                    "GET",
                    "https://api.test:8443/private-path"
                )
                .is_none()
            );
            assert_eq!(broken.calls.load(Ordering::SeqCst), 4);
            assert_eq!(runtime.telemetry().current_context(), parent);
        }
        begin(
            &ingress,
            &caps,
            Some(MANIFEST),
            "private-method",
            "https://api.test:8443/private-path",
        )
        .unwrap()
        .finish(&Ok(OutboundResponse {
            status: 799,
            headers: vec![],
            body: vec![],
        }));
        assert_eq!(runtime.telemetry().current_context(), parent);
        request.finish(200, None);
    });
    let child = spans
        .iter()
        .find(|s| s.get("name") == Some(&Json::String("HTTP client".into())))
        .unwrap();
    assert!(attr(child, "http.response.status_code", "intValue").is_none());
    assert_eq!(
        attr(child, "http.request.method", "stringValue"),
        Some(&Json::String("_OTHER".into()))
    );
    assert_eq!(
        attr(child, "error.type", "stringValue"),
        Some(&Json::String("other".into()))
    );
}
