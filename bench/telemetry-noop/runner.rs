//! Measurement-only binary added to a generated app; no production wiring is edited.
use ambit_caps::Random;
use ambit_server::http::{HeaderValue, Uri};
use ambit_server_native::StdClock;
use punk_server::{App, Handler, Request, Settings};
use std::{
    error::Error,
    hint::black_box,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Instant,
};

// Reuse the generated startup/activation helper instead of emulating telemetry.
#[path = "../telemetry.rs"]
mod telemetry;

struct CountRandom(Arc<AtomicU64>);
impl Random for CountRandom {
    fn fill(&self, out: &mut [u8]) {
        self.0.fetch_add(1, Ordering::Relaxed);
        out.fill(1);
    }
}

fn exporter_workers() -> Result<Option<usize>, Box<dyn Error>> {
    #[cfg(target_os = "linux")]
    {
        let mut count = 0;
        for task in std::fs::read_dir("/proc/self/task")? {
            let name = std::fs::read_to_string(task?.path().join("comm"))?;
            count += usize::from(name.trim() == "punk-otel");
        }
        Ok(Some(count))
    }
    #[cfg(not(target_os = "linux"))]
    {
        Ok(None)
    }
}

fn exercise(app: &App, uri: &Uri, iterations: u64) -> u64 {
    let mut checksum = 0u64;
    for _ in 0..iterations {
        let mut request = Request::new(Vec::new());
        *request.uri_mut() = uri.clone();
        request.headers_mut().insert(
            "traceparent",
            HeaderValue::from_static("00-11111111111111111111111111111111-2222222222222222-01"),
        );
        let response = black_box(app).handle(black_box(request));
        checksum += u64::from(response.status().as_u16()) + response.body().len() as u64;
        drop(black_box(response));
    }
    black_box(checksum)
}

fn main() -> Result<(), Box<dyn Error>> {
    if std::env::vars_os().any(|(key, _)| key.to_string_lossy().starts_with("OTEL_")) {
        return Err("the benchmark requires every OTEL_* variable to be unset".into());
    }
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.len() != 3 || !matches!(args[0].as_str(), "plain" | "clock") {
        return Err("usage: telemetry-noop plain|clock iterations warmup".into());
    }
    let iterations: u64 = args[1].parse()?;
    let warmup: u64 = args[2].parse()?;
    if !(1..=10_000_000).contains(&iterations) || warmup > 1_000_000 {
        return Err("iteration count is outside the benchmark bounds".into());
    }
    telemetry::validate_app_settings(telemetry_noop_bench::SETTINGS)?;
    #[cfg(not(feature = "otel"))]
    ambit_server_native::init_tracing();
    #[cfg(feature = "otel")]
    let owner = punk_server::telemetry::Owner::default();
    #[cfg(feature = "otel")]
    let installed = telemetry::native()?.install_subscriber(false)?;
    let random_draws = Arc::new(AtomicU64::new(0));
    let app = telemetry_noop_bench::init(
        StdClock::new(),
        CountRandom(random_draws.clone()),
        Settings::new(),
    )?;
    #[cfg(feature = "otel")]
    let app = telemetry::activate(&owner, installed, app)?.ok_or("startup was stopped")?;

    let uri: Uri = format!("/{}", args[0]).parse()?;
    let response = app.handle(Request::new(Vec::new()));
    assert_eq!(response.status().as_u16(), 200);
    assert_eq!(response.body(), b"ok");
    drop(response);
    let workers_before = exporter_workers()?;
    assert!(matches!(workers_before, None | Some(0)));
    assert_eq!(exercise(&app, &uri, warmup), warmup * 202);
    let bytes_before = punk_server::thread_live_bytes();
    let start = Instant::now();
    let checksum = exercise(&app, &uri, iterations);
    let elapsed = start.elapsed().as_nanos();
    let bytes_delta = punk_server::thread_live_bytes() - bytes_before;
    assert_eq!(checksum, iterations * 202);
    assert_eq!(bytes_delta, 0);
    let draws = random_draws.load(Ordering::Relaxed);
    assert_eq!(draws, 0, "disabled telemetry must not create IDs");
    let workers_after = exporter_workers()?;
    assert!(matches!(workers_after, None | Some(0)));
    #[cfg(feature = "otel")]
    owner.shutdown();
    let count = |value: Option<usize>| value.map_or("null".into(), |n| n.to_string());
    println!(
        "{{\"workload\":\"{}\",\"iterations\":{},\"warmup\":{},\"elapsed_ns\":{},\"checksum\":{},\"random_draws\":{},\"roc_bytes_delta\":{},\"otel_feature\":{},\"declared\":{},\"workers_before\":{},\"workers_after\":{}}}",
        args[0],
        iterations,
        warmup,
        elapsed,
        checksum,
        draws,
        bytes_delta,
        cfg!(feature = "otel"),
        option_env!("PUNK_TELEMETRY_OTLP").unwrap_or("false"),
        count(workers_before),
        count(workers_after),
    );
    Ok(())
}
