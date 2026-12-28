//! Real kernel/TCP regression for ADR 0031; deterministic IDs are fixture-only.
use hermit as _;
use punk_server::hermit_secrets::HermitSecrets;
use punk_server::telemetry;
use punk_server::telemetry_config::{ALLOW_PRIVATE, Config, ENDPOINT};
use punk_server::{HttpClient, OutboundRequest};
use punk_server_http::Client;
use punk_server_http::telemetry::OtlpTransport;
use punk_server_telemetry::{
    Context, Method, Operation, ParentMode, SpanId, StatusCode, TraceId, TraceParent,
};
use punk_server_telemetry_runtime::{Shutdown, Signal, Transport};
use std::time::{Duration, Instant};

fn main() {
    let app_endpoint = std::env::var("APP_ENDPOINT").expect("fixture app endpoint");
    let app_client = Client::new(&[&app_endpoint])
        .unwrap()
        .allow_private_ips(true)
        .with_timeout(Duration::from_secs(2));
    let callers: Vec<_> = (0..2)
        .map(|_| {
            let client = app_client.clone();
            let url = app_endpoint.clone();
            std::thread::spawn(move || {
                let response = client
                    .send(&OutboundRequest {
                        method: "GET".into(),
                        url,
                        headers: vec![],
                        body: vec![],
                    })
                    .expect("concurrent app HTTP exchange");
                assert_eq!(response.status, 200);
                assert_eq!(response.body, b"ok");
            })
        })
        .collect();
    for caller in callers {
        caller.join().unwrap();
    }
    println!("telemetry-hermit: concurrent app HTTP exchanges completed");

    let endpoint = std::env::var("OTEL_EXPORTER_OTLP_ENDPOINT").expect("fixture endpoint");
    let stall = std::env::var("STALL_ENDPOINT").expect("fixture stall endpoint");
    let secrets = HermitSecrets::load(true, &[]).expect("fixture secret channel");
    let headers = secrets
        .require("OTEL_EXPORTER_OTLP_HEADERS")
        .expect("fixture auth");
    let config = Config::from_sources(
        "punk-hermit-transport-fixture",
        |name| match name {
            ENDPOINT => Some(Ok(endpoint.clone())),
            ALLOW_PRIVATE => Some(Ok("true".into())),
            _ => None,
        },
        || Some(Ok(headers.to_owned())),
    )
    .unwrap();
    let prepared =
        telemetry::prepare(config, &[], OtlpTransport::new).expect("authorized host telemetry");
    assert!(prepared.inspect_transport(OtlpTransport::port).unwrap() > 0);
    let runtime = prepared.install(false).expect("host subscriber");
    let recorder = runtime.recorder().clone();
    let context = Context::request(
        TraceParent {
            trace_id: TraceId::from_bytes([0xab; 16]).unwrap(),
            span_id: SpanId::from_bytes([0xcd; 8]).unwrap(),
            sampled: true,
        },
        None,
        ParentMode::Link,
    );
    let status = StatusCode::new(200).unwrap();
    let operation = Operation::HttpServer {
        method: Method::Get,
        status,
    };
    let boundary = runtime.telemetry().boundary(context, operation.clone());
    boundary.span().in_scope(|| {
        tracing::info!("sanitized Hermit host log");
        log::info!("sanitized legacy Hermit log");
    });
    boundary.finish(operation, None);
    recorder.request(Method::Get, status, Duration::from_millis(3), None);
    assert_eq!(runtime.shutdown(), Shutdown::Completed);
    assert_eq!(recorder.stats().failed_exports, 0);
    println!("telemetry-hermit: traces and metrics exported");

    let mut transport =
        OtlpTransport::new(&stall, headers, true).expect("authorized stall receiver");
    let start = Instant::now();
    assert!(
        transport
            .send(Signal::Traces, "{}", start + Duration::from_secs(1))
            .is_err()
    );
    assert!(start.elapsed() < Duration::from_secs(2));
    // A kernel close may still be pending. Retries must fail promptly without
    // starting another helper/connection, and dropping the owner must not wait.
    let retry_start = Instant::now();
    for _ in 0..50 {
        assert!(
            transport
                .send(
                    Signal::Traces,
                    "{}",
                    Instant::now() + Duration::from_secs(1)
                )
                .is_err()
        );
    }
    drop(transport);
    assert!(retry_start.elapsed() < Duration::from_secs(1));
    println!("telemetry-hermit: stalled response deadline and bounded retries enforced");
    println!("telemetry-hermit: ok");
}
