//! Measurement-only binary added to a generated app; no production wiring is edited.
use ambit_caps::Random;
use ambit_server::http::{HeaderValue, Uri};
use ambit_server_native::{OsRandom, StdClock};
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
        OsRandom.fill(out);
    }
}

fn exporter_workers() -> Result<Option<usize>, Box<dyn Error>> {
    #[cfg(target_os = "linux")]
    {
        let mut count = 0;
        for task in std::fs::read_dir("/proc/self/task")? {
            let name = match std::fs::read_to_string(task?.path().join("comm")) {
                Ok(name) => name,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error.into()),
            };
            count += usize::from(name.trim() == "punk-otel");
        }
        Ok(Some(count))
    }
    #[cfg(not(target_os = "linux"))]
    {
        Ok(None)
    }
}

fn wait_for_workers(expected: usize) -> Result<Option<usize>, Box<dyn Error>> {
    // OS task visibility/name changes can briefly lag the lifecycle hook.
    // This bounded verification is outside all measured regions.
    let deadline = Instant::now() + std::time::Duration::from_secs(1);
    loop {
        let count = exporter_workers()?;
        if count.is_none_or(|n| n == expected) || Instant::now() >= deadline {
            return Ok(count);
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
}

fn request(app: &App, uri: &Uri) -> u64 {
    let mut request = Request::new(Vec::new());
    *request.uri_mut() = uri.clone();
    request.headers_mut().insert(
        "traceparent",
        HeaderValue::from_static("00-11111111111111111111111111111111-2222222222222222-01"),
    );
    let response = black_box(app).handle(black_box(request));
    let checksum = u64::from(response.status().as_u16()) + response.body().len() as u64;
    drop(black_box(response));
    black_box(checksum)
}

fn exercise(app: &App, uri: &Uri, iterations: u64) -> u64 {
    let mut checksum = 0u64;
    for _ in 0..iterations {
        checksum += request(app, uri);
    }
    black_box(checksum)
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.len() != 5
        || !matches!(args[0].as_str(), "plain" | "clock")
        || !matches!(args[4].as_str(), "disabled" | "active")
    {
        return Err(
            "usage: telemetry-noop plain|clock iterations warmup latency_count disabled|active"
                .into(),
        );
    }
    let active = args[4] == "active";
    if !active && std::env::vars_os().any(|(key, _)| key.to_string_lossy().starts_with("OTEL_")) {
        return Err("disabled modes require every OTEL_* variable to be unset".into());
    }
    if active && (!cfg!(feature = "otel") || std::env::var("OTEL_EXPORTER_OTLP_ENDPOINT").is_err())
    {
        return Err("active mode requires the feature and a local sink endpoint".into());
    }
    let iterations: u64 = args[1].parse()?;
    let warmup: u64 = args[2].parse()?;
    let latency_count: usize = args[3].parse()?;
    if !(1..=10_000_000).contains(&iterations)
        || warmup > 1_000_000
        || !(1..=100_000).contains(&latency_count)
    {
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
    let workers_before = wait_for_workers(usize::from(active))?;
    assert!(
        workers_before.is_none_or(|n| n == usize::from(active)),
        "worker count: {workers_before:?}"
    );
    assert_eq!(exercise(&app, &uri, warmup), warmup * 202);
    let bytes_before = punk_server::thread_live_bytes();
    let start = Instant::now();
    let checksum = exercise(&app, &uri, iterations);
    let elapsed = start.elapsed().as_nanos();
    let bytes_delta = punk_server::thread_live_bytes() - bytes_before;
    assert_eq!(checksum, iterations * 202);
    // A separate pass measures real individual request durations. Keep clock
    // reads and vector bookkeeping out of the aggregate throughput loop.
    let mut latencies = Vec::with_capacity(latency_count);
    let mut latency_checksum = 0;
    for _ in 0..latency_count {
        let start = Instant::now();
        latency_checksum += request(&app, &uri);
        latencies.push(start.elapsed().as_nanos());
    }
    assert_eq!(latency_checksum, latency_count as u64 * 202);
    assert_eq!(punk_server::thread_live_bytes() - bytes_before, 0);
    assert_eq!(bytes_delta, 0);
    let draws = random_draws.load(Ordering::Relaxed);
    assert_eq!(draws > 0, active, "only active telemetry must create IDs");
    let workers_after = exporter_workers()?;
    assert!(workers_after.is_none_or(|n| n == usize::from(active)));
    #[cfg(feature = "otel")]
    assert_eq!(
        owner.shutdown(),
        punk_server::telemetry::Shutdown::Completed
    );
    let workers_stopped = wait_for_workers(0)?;
    assert!(matches!(workers_stopped, None | Some(0)));
    // Fixed 10 ns upper-bound buckets bound precision explicitly and permit
    // exact pooling of histogram counts across processes without batch p99s.
    let mut histogram = std::collections::BTreeMap::<u128, usize>::new();
    for ns in latencies {
        *histogram.entry(ns.div_ceil(10) * 10).or_default() += 1;
    }
    let histogram = histogram
        .iter()
        .map(|(ns, count)| format!("\"{ns}\":{count}"))
        .collect::<Vec<_>>()
        .join(",");
    let count = |value: Option<usize>| value.map_or("null".into(), |n| n.to_string());
    println!(
        "{{\"workload\":\"{}\",\"iterations\":{},\"warmup\":{},\"elapsed_ns\":{},\"checksum\":{},\"random_draws\":{},\"roc_bytes_delta\":{},\"otel_feature\":{},\"declared\":{},\"workers_before\":{},\"workers_after\":{},\"workers_stopped\":{},\"latency_count\":{},\"latency_histogram_ns\":{{{}}}}}",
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
        count(workers_stopped),
        latency_count,
        histogram,
    );
    Ok(())
}
