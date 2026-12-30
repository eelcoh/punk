use super::*;
use crate::capabilities::Json;
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Shutdown, Signal, Transport};
use punk_server_telemetry_tracing::Telemetry;
use std::sync::{Arc, Mutex};

struct Capture(Arc<Mutex<Vec<(Signal, String)>>>);
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, _: Instant) -> Result<(), SendFailed> {
        self.0.lock().unwrap().push((signal, json.to_owned()));
        Ok(())
    }
}

fn metric(node: &Json) -> Option<&Json> {
    if node.get("name") == Some(&Json::String("punk.db.pool_wait_ms".into())) {
        return Some(node);
    }
    match node {
        Json::Array(items) => items.iter().find_map(metric),
        Json::Object(items) => items.iter().find_map(|(_, value)| metric(value)),
        _ => None,
    }
}

#[test]
fn only_the_typed_subscriber_enables_pool_recording() {
    for subscriber in [
        tracing::Dispatch::new(tracing::subscriber::NoSubscriber::default()),
        tracing::Dispatch::new(tracing_subscriber::registry()),
        tracing::Dispatch::new(Telemetry::default().subscriber(std::io::sink, false)),
    ] {
        tracing::dispatcher::with_default(&subscriber, || {
            let metrics = PoolMetrics::capture();
            assert!(!metrics.is_enabled());
            assert!(metrics.postgres_wait().started.is_none());
            metrics.mongo_wait(Duration::MAX);
        });
    }
}

#[test]
fn captured_pool_handle_works_off_thread_without_request_or_exporter_ownership() {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("pool-metrics-test").unwrap(),
        Capture(sent.clone()),
    )
    .unwrap();
    let telemetry = Telemetry::new(recorder);
    let metrics = tracing::subscriber::with_default(
        telemetry.subscriber(std::io::sink, false),
        PoolMetrics::capture,
    );
    assert!(metrics.is_enabled());
    let background = metrics.clone();
    std::thread::spawn(move || {
        assert!(tracing::Span::current().is_none());
        let checkout = background.postgres_wait();
        std::thread::sleep(Duration::from_millis(10));
        drop(checkout);
        background.mongo_wait(Duration::from_millis(5));
        background.mongo_wait(Duration::from_millis(7));
    })
    .join()
    .unwrap();
    // Both metrics handles are alive: neither holds the exporter owner open.
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    assert!(metrics.is_enabled());
    let sent = sent.lock().unwrap();
    assert!(sent.iter().all(|(signal, _)| *signal == Signal::Metrics));
    let root = Json::parse(&sent.last().unwrap().1).unwrap();
    let Json::Array(points) = metric(&root)
        .unwrap()
        .get("histogram")
        .unwrap()
        .get("dataPoints")
        .unwrap()
    else {
        panic!("pool histogram")
    };
    assert_eq!(points.len(), 2);
    for (point, backend, count) in [
        (&points[0], "postgresql", "1"),
        (&points[1], "mongodb", "2"),
    ] {
        assert_eq!(point.get("count"), Some(&Json::String(count.into())));
        let Json::Array(attrs) = point.get("attributes").unwrap() else {
            panic!("fixed backend label")
        };
        assert_eq!(attrs.len(), 1);
        assert_eq!(attrs[0].get("key"), Some(&Json::String("db.system".into())));
        assert_eq!(
            attrs[0].get("value").unwrap().get("stringValue"),
            Some(&Json::String(backend.into()))
        );
    }
    let Json::Number(postgres_sum) = points[0].get("sum").unwrap() else {
        panic!("postgres duration")
    };
    assert!(postgres_sum.parse::<f64>().unwrap() >= 10.0);
    assert_eq!(points[1].get("sum"), Some(&Json::Number("12".into())));
}
