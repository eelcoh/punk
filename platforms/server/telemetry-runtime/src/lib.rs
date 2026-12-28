//! Bounded exporter scheduling, without endpoint configuration or network APIs.
//! Request threads only enqueue via try_send and update bounded metric state.
//! The host supplies an authorized transport and owns the exporter lifetime.
#![forbid(unsafe_code)]

use punk_server_telemetry::metrics::{
    Metrics, RequestFailure, VerificationOutcome, encode_metrics,
};
use punk_server_telemetry::{Database, Method, ServiceName, Span, StatusCode, encode_traces};
use std::{
    io,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, Receiver, RecvTimeoutError, SyncSender},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub const QUEUE_CAPACITY: usize = 2048;
pub const BATCH_SIZE: usize = 64;
pub const EXPORT_INTERVAL: Duration = Duration::from_secs(5);
pub const EXPORT_TIMEOUT: Duration = Duration::from_secs(2);
pub const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(2);
const POLL_INTERVAL: Duration = Duration::from_millis(20);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Signal {
    Traces,
    Metrics,
}
impl Signal {
    pub fn path(self) -> &'static str {
        match self {
            Self::Traces => "/v1/traces",
            Self::Metrics => "/v1/metrics",
        }
    }
}

/// Deliberately excludes raw errors, URLs, credentials and response bodies.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SendFailed;

/// Called only on the exporter worker, with no aggregation lock held.
/// Implementations must enforce this monotonic deadline for the whole request
/// (including DNS/connect/TLS/read), refuse redirects, and apply ADR 0031's
/// TLS/SSRF/authorization policy. This crate provides no network implementation.
pub trait Transport: Send + 'static {
    fn send(&mut self, signal: Signal, json: &str, deadline: Instant) -> Result<(), SendFailed>;
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Stats {
    pub dropped_spans: u64,
    pub failed_exports: u64,
}

struct Shared {
    metrics: Mutex<Metrics>,
    dropped: AtomicU64,
    failed: AtomicU64,
    stopping: AtomicBool,
    shutdown_deadline: Mutex<Option<Instant>>,
}

#[derive(Clone)]
struct Active {
    sender: SyncSender<Span>,
    shared: Arc<Shared>,
}

/// Default is disabled: no allocation, lock, worker or clock access. Cloning a
/// recorder never takes ownership of shutdown; dropping it cannot join a worker.
#[derive(Clone, Default)]
pub struct Recorder {
    active: Option<Active>,
}

impl Recorder {
    /// A completed span is accepted or dropped immediately. Never waits for
    /// queue space, encoding or transport; this method takes no metrics lock.
    pub fn span(&self, span: Span) -> bool {
        let Some(active) = &self.active else {
            return false;
        };
        if active.shared.stopping.load(Ordering::Acquire) || active.sender.try_send(span).is_err() {
            add(&active.shared.dropped, 1);
            return false;
        }
        true
    }

    pub fn request(
        &self,
        method: Method,
        status: StatusCode,
        duration: Duration,
        failure: Option<RequestFailure>,
    ) {
        self.update(|m| m.request(method, status, duration, failure));
    }
    pub fn pool_wait(&self, database: Database, duration: Duration) {
        self.update(|m| m.pool_wait(database, duration));
    }
    pub fn verification(&self, outcome: VerificationOutcome) {
        self.update(|m| m.verification(outcome));
    }
    pub fn invalid_traceparent(&self) {
        self.update(Metrics::invalid_traceparent);
    }
    pub fn stats(&self) -> Stats {
        self.active
            .as_ref()
            .map(|a| Stats {
                dropped_spans: a.shared.dropped.load(Ordering::Relaxed),
                failed_exports: a.shared.failed.load(Ordering::Relaxed),
            })
            .unwrap_or_default()
    }
    fn update(&self, update: impl FnOnce(&mut Metrics)) {
        if let Some(active) = &self.active {
            // No callbacks, formatting, allocation or I/O inside this lock.
            let mut metrics = active
                .shared
                .metrics
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            update(&mut metrics);
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Shutdown {
    Completed,
    TimedOut,
    WorkerFailed,
}

#[derive(Clone, Copy)]
struct Timing {
    interval: Duration,
    request: Duration,
    shutdown: Duration,
}
impl Default for Timing {
    fn default() -> Self {
        Self {
            interval: EXPORT_INTERVAL,
            request: EXPORT_TIMEOUT,
            shutdown: SHUTDOWN_TIMEOUT,
        }
    }
}

/// One worker per enabled server. Construct only after endpoint authorization;
/// absent/empty endpoint must instead leave Recorder::default() installed.
/// The host stops incoming requests and drains handlers before shutdown.
pub struct Exporter {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
    done: Receiver<()>,
    timing: Timing,
}

/// Authorized exporter state with no worker yet. This lets host startup
/// install its subscriber and apply egress lockdown before starting a thread.
/// Dropping it closes the queue and releases the transport synchronously.
#[must_use = "start the prepared exporter or drop it to close recording"]
pub struct Prepared<T: Transport> {
    state: Option<PreparedState<T>>,
}
struct PreparedState<T: Transport> {
    service: ServiceName,
    transport: T,
    receiver: Receiver<Span>,
    shared: Arc<Shared>,
    start: u64,
    timing: Timing,
}
impl<T: Transport> Drop for Prepared<T> {
    fn drop(&mut self) {
        if let Some(state) = &self.state {
            state.shared.stopping.store(true, Ordering::Release);
        }
    }
}
impl<T: Transport> Prepared<T> {
    pub fn start(mut self) -> io::Result<Exporter> {
        let PreparedState {
            service,
            transport,
            receiver,
            shared,
            start,
            timing,
        } = self.state.take().expect("prepared exporter state");
        let (finished, done) = mpsc::sync_channel(1);
        let worker_shared = shared.clone();
        let worker = thread::Builder::new()
            .name("punk-otel".into())
            .spawn(move || {
                run(service, transport, receiver, &worker_shared, start, timing);
                let _ = finished.try_send(());
            })
            .inspect_err(|_| {
                shared.stopping.store(true, Ordering::Release);
            })?;
        Ok(Exporter {
            shared,
            worker: Some(worker),
            done,
            timing,
        })
    }
}

impl Exporter {
    /// Allocates bounded recording state, but starts no thread and performs no
    /// transport I/O. Call only when configured and authorized; disabled hosts
    /// retain Recorder::default() instead. The caller chooses when to start.
    pub fn prepare<T: Transport>(service: ServiceName, transport: T) -> (Recorder, Prepared<T>) {
        Self::prepare_with_timing(service, transport, Timing::default())
    }
    fn prepare_with_timing<T: Transport>(
        service: ServiceName,
        transport: T,
        timing: Timing,
    ) -> (Recorder, Prepared<T>) {
        let start = unix_ns();
        let shared = Arc::new(Shared {
            metrics: Mutex::new(Metrics::new(start)),
            dropped: AtomicU64::new(0),
            failed: AtomicU64::new(0),
            stopping: AtomicBool::new(false),
            shutdown_deadline: Mutex::new(None),
        });
        let (sender, receiver) = mpsc::sync_channel(QUEUE_CAPACITY);
        (
            Recorder {
                active: Some(Active {
                    sender,
                    shared: shared.clone(),
                }),
            },
            Prepared {
                state: Some(PreparedState {
                    service,
                    transport,
                    receiver,
                    shared,
                    start,
                    timing,
                }),
            },
        )
    }
    pub fn start(service: ServiceName, transport: impl Transport) -> io::Result<(Recorder, Self)> {
        Self::start_with_timing(service, transport, Timing::default())
    }
    fn start_with_timing(
        service: ServiceName,
        transport: impl Transport,
        timing: Timing,
    ) -> io::Result<(Recorder, Self)> {
        let (recorder, prepared) = Self::prepare_with_timing(service, transport, timing);
        Ok((recorder, prepared.start()?))
    }
    /// One final best-effort drain/flush. Returns within the shutdown budget
    /// even if a buggy transport ignores its deadline (the worker is detached,
    /// never joined until it has finished). No further exports are retried.
    pub fn shutdown(mut self) -> Shutdown {
        self.stop()
    }
    fn stop(&mut self) -> Shutdown {
        let Some(worker) = self.worker.take() else {
            return Shutdown::Completed;
        };
        let deadline = Instant::now() + self.timing.shutdown;
        *self
            .shared
            .shutdown_deadline
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(deadline);
        self.shared.stopping.store(true, Ordering::Release);
        match receive_until(&self.done, deadline) {
            Ok(()) | Err(RecvTimeoutError::Disconnected) => match worker.join() {
                Ok(()) => Shutdown::Completed,
                Err(_) => Shutdown::WorkerFailed,
            },
            Err(RecvTimeoutError::Timeout) => {
                drop(worker);
                Shutdown::TimedOut
            }
        }
    }
}
impl Drop for Exporter {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

// Hermit 0.13.2 can retain a timed-out futex waiter in PARKING_LOT after
// removing it from the scheduler's blocked list. A simultaneous channel wake
// then panics in BlockedTaskQueue::custom_wakeup. Do not park these receivers
// with a timeout there. Native receivers retain their blocking wake-up path.
fn receive_until<T>(receiver: &Receiver<T>, deadline: Instant) -> Result<T, RecvTimeoutError> {
    #[cfg(target_os = "hermit")]
    {
        receive_polling(receiver, deadline)
    }
    #[cfg(not(target_os = "hermit"))]
    {
        receiver.recv_timeout(deadline.saturating_duration_since(Instant::now()))
    }
}

#[cfg(any(target_os = "hermit", test))]
fn receive_polling<T>(receiver: &Receiver<T>, deadline: Instant) -> Result<T, RecvTimeoutError> {
    loop {
        match receiver.try_recv() {
            Ok(value) => return Ok(value),
            Err(mpsc::TryRecvError::Disconnected) => return Err(RecvTimeoutError::Disconnected),
            Err(mpsc::TryRecvError::Empty) => {}
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(RecvTimeoutError::Timeout);
        }
        thread::sleep(remaining.min(POLL_INTERVAL));
    }
}

fn unix_ns() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
        .min(u128::from(u64::MAX)) as u64
}
fn add(counter: &AtomicU64, amount: u64) {
    let _ = counter.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
        Some(n.saturating_add(amount))
    });
}

fn run(
    service: ServiceName,
    mut transport: impl Transport,
    receiver: Receiver<Span>,
    shared: &Shared,
    start: u64,
    timing: Timing,
) {
    let mut batch = Vec::with_capacity(BATCH_SIZE);
    // Allocate before taking the metric lock. clone_from reuses this capacity.
    let mut snapshot = Metrics::new(start);
    let mut last_time = start;
    let mut last_drops = 0;
    let mut next = Instant::now() + timing.interval;
    loop {
        if shared.stopping.load(Ordering::Acquire) {
            break;
        }
        let wait = next
            .saturating_duration_since(Instant::now())
            .min(POLL_INTERVAL);
        match receive_until(&receiver, Instant::now() + wait) {
            Ok(span) => batch.push(span),
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {}
        }
        if batch.len() == BATCH_SIZE || Instant::now() >= next {
            traces(
                &service,
                &mut batch,
                &mut transport,
                shared,
                Instant::now() + timing.request,
            );
        }
        if Instant::now() >= next {
            metrics(
                &service,
                &mut snapshot,
                shared,
                &mut last_time,
                &mut last_drops,
                &mut transport,
                Instant::now() + timing.request,
            );
            next = Instant::now() + timing.interval;
        }
    }
    // No new producers after Draining has finished. Drain at most the fixed
    // queue capacity, with a single overall final-flush deadline for all sends.
    let deadline = shared
        .shutdown_deadline
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .unwrap_or_else(|| Instant::now() + timing.shutdown);
    for _ in 0..QUEUE_CAPACITY {
        if batch.len() == BATCH_SIZE {
            traces(&service, &mut batch, &mut transport, shared, deadline);
        }
        if Instant::now() >= deadline {
            break;
        }
        match receiver.try_recv() {
            Ok(span) => batch.push(span),
            Err(_) => break,
        }
    }
    traces(&service, &mut batch, &mut transport, shared, deadline);
    metrics(
        &service,
        &mut snapshot,
        shared,
        &mut last_time,
        &mut last_drops,
        &mut transport,
        deadline,
    );
}

fn send(
    transport: &mut impl Transport,
    signal: Signal,
    payload: Result<String, punk_server_telemetry::Error>,
    shared: &Shared,
    deadline: Instant,
) {
    if Instant::now() >= deadline {
        add(&shared.failed, 1);
        return;
    }
    match payload {
        Ok(payload) => {
            if transport.send(signal, &payload, deadline).is_err() {
                add(&shared.failed, 1);
            }
        }
        Err(_) => add(&shared.failed, 1),
    }
}
fn traces(
    service: &ServiceName,
    batch: &mut Vec<Span>,
    transport: &mut impl Transport,
    shared: &Shared,
    deadline: Instant,
) {
    if batch.is_empty() {
        return;
    }
    send(
        transport,
        Signal::Traces,
        encode_traces(service, batch),
        shared,
        deadline,
    );
    batch.clear();
}
#[allow(clippy::too_many_arguments)]
fn metrics(
    service: &ServiceName,
    snapshot: &mut Metrics,
    shared: &Shared,
    last_time: &mut u64,
    last_drops: &mut u64,
    transport: &mut impl Transport,
    deadline: Instant,
) {
    let drops = shared.dropped.load(Ordering::Relaxed);
    {
        let mut metrics = shared.metrics.lock().unwrap_or_else(|e| e.into_inner());
        metrics.dropped_spans(drops.saturating_sub(*last_drops));
        snapshot.clone_from(&metrics);
    }
    *last_drops = drops;
    *last_time = unix_ns().max(*last_time);
    send(
        transport,
        Signal::Metrics,
        encode_metrics(service, snapshot, *last_time),
        shared,
        deadline,
    );
}

#[cfg(test)]
mod tests;
