//! Real kernel/TCP regression for ADR 0031; deterministic IDs are fixture-only.
use hermit as _;
use punk_server::hermit_secrets::HermitSecrets;
use punk_server::telemetry;
use punk_server::telemetry_config::{ALLOW_PRIVATE, Config, ENDPOINT};
use punk_server::{Handler, HttpClient, OutboundRequest, Request, Response};
use punk_server_http::Client;
use punk_server_http::telemetry::OtlpTransport;
use punk_server_telemetry::{
    Context, Method, Operation, ParentMode, SpanId, StatusCode, TraceId, TraceParent,
};
use punk_server_telemetry_runtime::{Shutdown, Signal, Transport};
use std::io::Write;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};

struct InFlight<F>(F);
impl<F: Fn() -> Response + Send + Sync + 'static> Handler for InFlight<F> {
    fn handle(&self, _: Request) -> Response {
        (self.0)()
    }
}

fn main() {
    let app_endpoint = std::env::var("APP_ENDPOINT").expect("fixture app endpoint");
    let app_client = Client::new(&[&app_endpoint])
        .unwrap()
        .allow_private_ips(true)
        .with_timeout(Duration::from_secs(2));
    // DHCP is an asynchronous kernel task; main can start before an address
    // exists. Wait for one fixture-only exchange before testing concurrency.
    let warmup = app_client.clone().with_timeout(Duration::from_secs(1));
    let ready_deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if warmup
            .send(&OutboundRequest {
                method: "GET".into(),
                url: format!("{app_endpoint}/warmup"),
                headers: vec![],
                body: vec![],
            })
            .is_ok_and(|response| response.status == 200)
        {
            break;
        }
        assert!(
            Instant::now() < ready_deadline,
            "fixture network did not become ready"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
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
    let timeout = std::env::var("SHUTDOWN_TEST_MODE").is_ok_and(|value| value == "timeout");
    let secrets = HermitSecrets::load(true, &[]).expect("fixture secret channel");
    let headers = secrets
        .require("OTEL_EXPORTER_OTLP_HEADERS")
        .expect("fixture auth");
    let config = Config::from_sources(
        "punk-hermit-transport-fixture",
        |name| match name {
            ENDPOINT => Some(Ok(if timeout {
                stall.clone()
            } else {
                endpoint.clone()
            })),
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
    // Keep a real host-owned exporter alive while a Handler is in flight. Its
    // boundary closes only after the serial shutdown has begun draining.
    let telemetry = runtime.telemetry().clone();
    let release = Arc::new(AtomicBool::new(false));
    let handler_release = release.clone();
    let request_done = Arc::new(AtomicBool::new(false));
    let handler_done = request_done.clone();
    let request_recorder = recorder.clone();
    let (entered, waiting) = std::sync::mpsc::sync_channel(1);
    let handler = punk_server::microvm::guest::Draining::new(InFlight(move || {
        entered.send(()).unwrap();
        while !handler_release.load(Ordering::Acquire) {
            std::thread::sleep(Duration::from_millis(5));
        }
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
        let boundary = telemetry.boundary(context, operation.clone());
        boundary.span().in_scope(|| {
            tracing::info!("sanitized Hermit host log");
            log::info!("sanitized legacy Hermit log");
        });
        boundary.finish(operation, None);
        request_recorder.request(Method::Get, status, Duration::from_millis(3), None);

        handler_done.store(true, Ordering::Release);
        println!("telemetry-hermit: request completed");
        Response::new(Vec::new())
    }));
    let drain = handler.drain();
    let control = drain.clone();
    std::thread::spawn(move || {
        while !control.is_draining() {
            std::thread::sleep(Duration::from_millis(5));
        }
        std::thread::sleep(Duration::from_millis(100));
        release.store(true, Ordering::Release);
    });
    let handler = handler
        .stop_on_shutdown_line_then(move || {
            assert_eq!(drain.running(), 0);
            assert!(request_done.load(Ordering::Acquire));
            println!("telemetry-hermit: shutdown flush started");
            std::io::stdout().flush().unwrap();
            let result = runtime.shutdown();
            assert_ne!(result, Shutdown::WorkerFailed);
            if !timeout {
                assert_eq!(result, Shutdown::Completed);
                assert_eq!(recorder.stats().failed_exports, 0);
                println!("telemetry-hermit: traces and metrics exported");
                println!("telemetry-hermit: ok");
            } else {
                println!("telemetry-hermit: bounded shutdown flush returned");
            }
            std::io::stdout().flush().unwrap();
        })
        .expect("single shutdown reader");
    std::thread::spawn(move || handler.handle(Request::new(Vec::new())));
    waiting.recv().unwrap();
    println!("telemetry-hermit: request in flight");
    std::io::stdout().flush().unwrap();
    loop {
        std::thread::park();
    }
}
