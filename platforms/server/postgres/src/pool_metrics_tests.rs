use super::*;
use punk_server::capabilities::Json;
use punk_server::telemetry::Telemetry;
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Shutdown, Signal, Transport};
use std::sync::mpsc;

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
fn real_checkout_contention_and_deadline_failures_record_without_query_samples() {
    let Some((_owner, original)) = testing::database("codex2_pool_telemetry", "") else {
        return;
    };
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("postgres-pool-test").unwrap(),
        Capture(sent.clone()),
    )
    .unwrap();
    let telemetry = Telemetry::new(recorder);
    let db = tracing::subscriber::with_default(telemetry.subscriber(std::io::sink, false), || {
        Postgres::with_tls(original.pool.config.clone(), original.pool.tls.clone(), 1)
    });
    // The configuration builder must retain the captured backend handle.
    let db = db.with_statement_timeout(None);
    assert!(db.pool.metrics.is_enabled());

    let held = db.pool.take().unwrap();
    let worker_db = db.clone();
    let (ready, waiting) = mpsc::channel();
    let (done, completed) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        ready.send(()).unwrap();
        done.send(worker_db.run("SELECT 1::bigint", &[]).unwrap().rows)
            .unwrap();
    });
    waiting.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(matches!(
        completed.recv_timeout(Duration::from_millis(40)),
        Err(mpsc::RecvTimeoutError::Timeout)
    ));
    db.pool.give_back(held);
    assert_eq!(
        completed.recv_timeout(Duration::from_secs(5)).unwrap(),
        vec![vec![Value::Int(1)]]
    );
    worker.join().unwrap();

    let held = db.pool.take().unwrap();
    let failure = punk_server::with_request_deadline(Duration::from_millis(40), || {
        db.pool.take().err().unwrap()
    });
    assert_eq!(failure.code, "57014");
    db.pool.give_back(held);
    let mut tx = db.begin(&[]).unwrap();
    tx.run("SELECT 'private-query-value'::text", &[]).unwrap();
    tx.run("SELECT 2::bigint", &[]).unwrap();
    tx.commit().unwrap();

    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let sent = sent.lock().unwrap();
    assert!(sent.iter().all(|(signal, _)| *signal == Signal::Metrics));
    for (_, json) in sent.iter() {
        assert!(!json.contains("private"));
        assert!(!json.contains("SELECT"));
        assert!(!json.contains("codex2_pool"));
    }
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
    assert_eq!(points[0].get("count"), Some(&Json::String("5".into())));
    assert_eq!(points[1].get("count"), Some(&Json::String("0".into())));
    let Json::Number(sum) = points[0].get("sum").unwrap() else {
        panic!("checkout duration")
    };
    assert!(sum.parse::<f64>().unwrap() >= 40.0);
}
