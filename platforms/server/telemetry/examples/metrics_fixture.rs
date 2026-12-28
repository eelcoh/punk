//! Deterministic cumulative metric snapshots for the real Collector test.
use core::time::Duration;
use punk_server_telemetry::metrics::{
    Metrics, RequestFailure, VerificationOutcome, encode_metrics,
};
use punk_server_telemetry::{Database, Method, ServiceName, StatusCode};

fn main() {
    let mut metrics = Metrics::new(1_800_000_000_000_000_001);
    if std::env::args().nth(1).as_deref() == Some("overflow") {
        for status in 100..=599 {
            metrics.request(
                Method::Get,
                StatusCode::new(status).unwrap(),
                Duration::from_millis(5),
                None,
            );
        }
        // Existing series remain exact after the limit is reached.
        metrics.request(
            Method::Get,
            StatusCode::new(200).unwrap(),
            Duration::ZERO,
            None,
        );
    } else {
        metrics.request(
            Method::Get,
            StatusCode::new(200).unwrap(),
            Duration::from_micros(500),
            None,
        );
        metrics.request(
            Method::Get,
            StatusCode::new(200).unwrap(),
            Duration::from_millis(5),
            None,
        );
        metrics.request(
            Method::from_http("PRIVATE /users/alice@example.test?token=private-token"),
            StatusCode::new(500).unwrap(),
            Duration::from_millis(25),
            Some(RequestFailure::Trap),
        );
        metrics.request(
            Method::Post,
            StatusCode::new(504).unwrap(),
            Duration::from_millis(10001),
            Some(RequestFailure::Timeout),
        );
        metrics.request(
            Method::Post,
            StatusCode::new(500).unwrap(),
            Duration::from_millis(1),
            Some(RequestFailure::MemoryLimit),
        );
        metrics.pool_wait(Database::Postgres, Duration::from_millis(5));
        metrics.pool_wait(Database::Mongo, Duration::from_millis(10));
        metrics.verification(VerificationOutcome::Accepted);
        metrics.verification(VerificationOutcome::Accepted);
        metrics.verification(VerificationOutcome::Rejected);
        metrics.invalid_traceparent();
        // Beyond JavaScript's exact integer range: the Collector must preserve it.
        metrics.dropped_spans(9_007_199_254_740_993);
    }
    let service = ServiceName::new("punk-metrics-fixture").unwrap();
    println!(
        "{}",
        encode_metrics(&service, &metrics, 1_800_000_001_000_000_003).unwrap()
    );
}
