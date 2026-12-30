use super::*;
use crate::capabilities::Json;
use crate::{App, RocList, RocStr, Settings, with_app};
use ambit_caps::Random;
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Signal};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::{Duration, Instant, SystemTime};

const KEY: &str = "private-signing-key-with-at-least-32-bytes";
const INPUT: &[u8] = b"private-message";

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
fn collect(f: impl FnOnce(&Runtime)) -> Vec<(Signal, String)> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("verification-test").unwrap(),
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
    assert_eq!(runtime.shutdown(), Shutdown::Completed);
    let sent = Arc::try_unwrap(sent).unwrap().into_inner().unwrap();
    for (_, json) in &sent {
        assert!(!json.contains("private"), "verification input reached OTLP");
    }
    sent
}
fn find<'a>(node: &'a Json, name: &str) -> Option<&'a Json> {
    if node.get("name") == Some(&Json::String(name.into())) {
        return Some(node);
    }
    match node {
        Json::Array(items) => items.iter().find_map(|value| find(value, name)),
        Json::Object(items) => items.iter().find_map(|(_, value)| find(value, name)),
        _ => None,
    }
}
fn counters(sent: &[(Signal, String)]) -> Vec<(String, u64)> {
    let json = &sent
        .iter()
        .rev()
        .find(|(signal, _)| *signal == Signal::Metrics)
        .unwrap()
        .1;
    let root = Json::parse(json).unwrap();
    let metric = find(&root, "punk.secret.verifications").unwrap();
    let Json::Array(points) = metric.get("sum").unwrap().get("dataPoints").unwrap() else {
        panic!("points")
    };
    points
        .iter()
        .map(|point| {
            let Json::Array(attrs) = point.get("attributes").unwrap() else {
                panic!("attrs")
            };
            assert_eq!(attrs.len(), 1, "no secret or setting labels");
            assert_eq!(attrs[0].get("key"), Some(&Json::String("outcome".into())));
            let Json::String(outcome) = attrs[0].get("value").unwrap().get("stringValue").unwrap()
            else {
                panic!("outcome")
            };
            let Json::String(value) = point.get("asInt").unwrap() else {
                panic!("counter")
            };
            (outcome.clone(), value.parse().unwrap())
        })
        .collect()
}
fn verify(key: &str, input: &[u8], mac: &[u8]) -> u8 {
    crate::roc_secret_verify_hmac_sha256(
        RocStr::new(key),
        RocList::from_bytes(input),
        RocList::from_bytes(mac),
    )
}
fn span_count(sent: &[(Signal, String)]) -> usize {
    fn count(node: &Json) -> usize {
        match node {
            Json::Object(items) => items
                .iter()
                .map(|(key, value)| {
                    if key == "spans" {
                        match value {
                            Json::Array(spans) => spans.len(),
                            _ => panic!("spans"),
                        }
                    } else {
                        count(value)
                    }
                })
                .sum(),
            Json::Array(items) => items.iter().map(count).sum(),
            _ => 0,
        }
    }
    sent.iter()
        .filter(|(signal, _)| *signal == Signal::Traces)
        .map(|(_, json)| count(&Json::parse(json).unwrap()))
        .sum()
}

#[test]
fn actual_hosted_checks_count_only_fixed_outcomes_without_secret_spans() {
    let caps = Caps::default();
    let sent = collect(|runtime| {
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_telemetry(runtime);
        let request = app
            .telemetry
            .begin(&ambit_server::http::Request::new(vec![]), &caps)
            .unwrap();
        let parent = runtime.telemetry().current_context();
        with_app(&app, || {
            let signed =
                crate::roc_secret_sign_hmac_sha256(RocStr::new(KEY), RocList::from_bytes(INPUT));
            assert_eq!(verify(KEY, INPUT, signed.as_slice()), 1);
            let mut changed = signed.as_slice().to_vec();
            changed[0] ^= 1;
            assert_eq!(verify(KEY, INPUT, &changed), 0);
            assert_eq!(verify("private-short", INPUT, signed.as_slice()), 0);
            assert_eq!(verify(KEY, INPUT, &[]), 0);
            assert_eq!(runtime.telemetry().current_context(), parent);
        });
        request.finish(200, None);
    });
    assert_eq!(
        counters(&sent),
        [("accepted".into(), 1), ("rejected".into(), 3)]
    );
    assert_eq!(
        span_count(&sent),
        1,
        "only the request span; no verification or signing spans"
    );
    assert_eq!(
        caps.0.load(Ordering::SeqCst),
        2,
        "only incoming request IDs"
    );
}

#[test]
fn disabled_app_and_no_app_preserve_results_without_recording_or_randomness() {
    let caps = Caps::default();
    let mac = crate::sign_hmac_sha256(KEY.as_bytes(), INPUT).unwrap();
    let sent = collect(|_| {
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new()).unwrap();
        with_app(&app, || {
            assert_eq!(verify(KEY, INPUT, &mac), 1);
            assert_eq!(verify(KEY, INPUT, &[]), 0);
        });
        // This hosted function historically also works without an App. It
        // must not acquire app()'s abort behavior or simulation scheduling.
        assert_eq!(verify(KEY, INPUT, &mac), 1);
        assert_eq!(verify(KEY, INPUT, &[]), 0);
    });
    assert_eq!(
        counters(&sent),
        [("accepted".into(), 0), ("rejected".into(), 0)]
    );
    assert_eq!(span_count(&sent), 0);
    assert_eq!(caps.0.load(Ordering::SeqCst), 0);
}

#[test]
fn enabled_app_can_record_a_verification_without_opening_a_trace() {
    let caps = Caps::default();
    let mac = crate::sign_hmac_sha256(KEY.as_bytes(), INPUT).unwrap();
    let sent = collect(|runtime| {
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_telemetry(runtime);
        with_app(&app, || {
            assert_eq!(verify(KEY, INPUT, &mac), 1);
        });
    });
    assert_eq!(
        counters(&sent),
        [("accepted".into(), 1), ("rejected".into(), 0)]
    );
    assert_eq!(
        span_count(&sent),
        0,
        "a metric never manufactures a request/root span"
    );
    assert_eq!(caps.0.load(Ordering::SeqCst), 0);
}
