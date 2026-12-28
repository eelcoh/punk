use super::*;
use punk_server_telemetry::{Context, Operation, ParentMode, SpanId, TraceId, TraceParent};

fn span() -> Span {
    Span::new(
        Context::request(
            TraceParent {
                trace_id: TraceId::from_bytes([1; 16]).unwrap(),
                span_id: SpanId::from_bytes([2; 8]).unwrap(),
                sampled: true,
            },
            None,
            ParentMode::Link,
        ),
        Operation::HttpServer {
            method: Method::Get,
            status: StatusCode::new(200).unwrap(),
        },
        1,
        2,
        None,
    )
    .unwrap()
}
fn timing() -> Timing {
    Timing {
        interval: Duration::from_secs(60),
        request: Duration::from_millis(100),
        shutdown: Duration::from_secs(1),
    }
}
struct Capture(mpsc::Sender<(Signal, String)>);
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, deadline: Instant) -> Result<(), SendFailed> {
        assert!(Instant::now() < deadline);
        assert!(deadline.saturating_duration_since(Instant::now()) <= SHUTDOWN_TIMEOUT);
        self.0
            .send((signal, json.to_owned()))
            .map_err(|_| SendFailed)
    }
}
struct Gate {
    entered: mpsc::Sender<()>,
    release: Option<Receiver<()>>,
    finished: mpsc::Sender<()>,
    capture: Capture,
}
impl Transport for Gate {
    fn send(&mut self, signal: Signal, json: &str, deadline: Instant) -> Result<(), SendFailed> {
        if let Some(gate) = self.release.take() {
            let _ = self.entered.send(());
            // Deliberately buggy transport, ignoring its deadline. Shutdown
            // must still return; dropping the test sender also releases it.
            let _ = gate.recv();
        }
        // Unlike a real transport this test gate may pass its deadline.
        self.capture
            .0
            .send((signal, json.to_owned()))
            .map_err(|_| SendFailed)?;
        let _ = deadline;
        Ok(())
    }
}
impl Drop for Gate {
    fn drop(&mut self) {
        let _ = self.finished.send(());
    }
}

#[test]
fn disabled_recorder_has_no_state_or_side_effects() {
    let recorder = Recorder::default();
    assert!(recorder.active.is_none());
    assert!(!recorder.span(span()));
    recorder.request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::MAX,
        None,
    );
    recorder.verification(VerificationOutcome::Accepted);
    recorder.pool_wait(Database::Postgres, Duration::MAX);
    recorder.invalid_traceparent();
    assert_eq!(recorder.stats(), Stats::default());
    assert_eq!(recorder.clone().stats(), Stats::default());
}

#[test]
fn slow_transport_keeps_request_path_nonblocking_and_queue_exactly_bounded() {
    let (entered_tx, entered) = mpsc::channel();
    let (release, gate) = mpsc::channel();
    let (finished_tx, finished) = mpsc::channel();
    let (sent, received) = mpsc::channel();
    let (recorder, exporter) = Exporter::start_with_timing(
        ServiceName::new("test").unwrap(),
        Gate {
            entered: entered_tx,
            release: Some(gate),
            finished: finished_tx,
            capture: Capture(sent),
        },
        timing(),
    )
    .unwrap();
    for _ in 0..BATCH_SIZE {
        assert!(recorder.span(span()));
    }
    entered.recv_timeout(Duration::from_secs(2)).unwrap();
    let producer = recorder.clone();
    let (done_tx, done) = mpsc::channel();
    let request = thread::spawn(move || {
        let mut accepted = 0;
        for _ in 0..QUEUE_CAPACITY + 17 {
            accepted += usize::from(producer.span(span()));
        }
        // The worker is blocked in transport: it must hold no metrics lock.
        producer.request(
            Method::Get,
            StatusCode::new(500).unwrap(),
            Duration::from_millis(5),
            Some(RequestFailure::Trap),
        );
        producer.verification(VerificationOutcome::Rejected);
        done_tx.send(accepted).unwrap();
    });
    assert_eq!(
        done.recv_timeout(Duration::from_secs(2)).unwrap(),
        QUEUE_CAPACITY
    );
    request.join().unwrap();
    assert_eq!(recorder.stats().dropped_spans, 17);
    release.send(()).unwrap();
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    finished.recv_timeout(Duration::from_secs(2)).unwrap();
    let mut exported = 0;
    let mut final_metrics = None;
    for (signal, json) in received.try_iter() {
        match signal {
            Signal::Traces => exported += json.matches("\"name\":\"HTTP request\"").count(),
            Signal::Metrics => final_metrics = Some(json),
        }
    }
    assert_eq!(exported, BATCH_SIZE + QUEUE_CAPACITY);
    let json = final_metrics.unwrap();
    assert!(
        json.split("punk.telemetry.dropped_spans")
            .nth(1)
            .unwrap()
            .contains("\"asInt\":\"17\"")
    );
    assert!(json.contains("UNMATCHED"));
    assert!(!recorder.span(span()));
    assert_eq!(recorder.stats().dropped_spans, 18);
}

#[test]
fn shutdown_is_bounded_even_when_transport_ignores_deadline() {
    let (entered_tx, entered) = mpsc::channel();
    let (release, gate) = mpsc::channel();
    let (finished_tx, finished) = mpsc::channel();
    let (sent, _received) = mpsc::channel();
    let config = Timing {
        shutdown: Duration::from_millis(40),
        ..timing()
    };
    let (recorder, exporter) = Exporter::start_with_timing(
        ServiceName::new("test").unwrap(),
        Gate {
            entered: entered_tx,
            release: Some(gate),
            finished: finished_tx,
            capture: Capture(sent),
        },
        config,
    )
    .unwrap();
    for _ in 0..BATCH_SIZE {
        assert!(recorder.span(span()));
    }
    entered.recv_timeout(Duration::from_secs(2)).unwrap();
    let (outcome_tx, outcome) = mpsc::channel();
    let shutdown = thread::spawn(move || outcome_tx.send(exporter.shutdown()).unwrap());
    assert_eq!(
        outcome.recv_timeout(Duration::from_secs(1)).unwrap(),
        Shutdown::TimedOut
    );
    shutdown.join().unwrap();
    assert!(!recorder.span(span()));
    release.send(()).unwrap();
    // The test releases the intentionally stuck transport and proves that the
    // detached worker eventually exits, rather than leaking it into other tests.
    finished.recv_timeout(Duration::from_secs(2)).unwrap();
}

#[test]
fn final_flush_sends_partial_batch_and_metrics_once_with_live_recorders() {
    let (sent, received) = mpsc::channel();
    let (recorder, exporter) =
        Exporter::start_with_timing(ServiceName::new("test").unwrap(), Capture(sent), timing())
            .unwrap();
    let still_live = recorder.clone();
    assert!(recorder.span(span()));
    recorder.request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::from_millis(5),
        None,
    );
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let payloads: Vec<_> = received.try_iter().collect();
    assert_eq!(payloads.len(), 2);
    assert_eq!(payloads[0].0, Signal::Traces);
    assert_eq!(
        payloads[0].1.matches("\"name\":\"HTTP request\"").count(),
        1
    );
    assert_eq!(payloads[1].0, Signal::Metrics);
    assert!(!still_live.span(span()));
}

#[test]
fn periodic_metrics_remain_cumulative_and_export_without_spans() {
    let (sent, received) = mpsc::channel();
    let config = Timing {
        interval: Duration::from_millis(20),
        ..timing()
    };
    let (recorder, exporter) =
        Exporter::start_with_timing(ServiceName::new("test").unwrap(), Capture(sent), config)
            .unwrap();
    recorder.request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::from_millis(1),
        None,
    );
    let deadline = Instant::now() + Duration::from_secs(2);
    let first = loop {
        let (signal, json) = received
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .unwrap();
        assert_eq!(signal, Signal::Metrics);
        if json.contains("\"count\":\"1\"") {
            break json;
        }
    };
    recorder.request(
        Method::Get,
        StatusCode::new(200).unwrap(),
        Duration::from_millis(1),
        None,
    );
    let mut second = String::new();
    for _ in 0..20 {
        let (signal, json) = received.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(signal, Signal::Metrics);
        if json.contains("\"count\":\"2\"") {
            second = json;
            break;
        }
    }
    assert!(first.contains("\"count\":\"1\""));
    assert!(second.contains("\"count\":\"2\""));
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
}

#[test]
fn transport_failures_are_counted_without_retrying_trace_batches() {
    struct Fails(mpsc::Sender<Signal>);
    impl Transport for Fails {
        fn send(&mut self, signal: Signal, _: &str, _: Instant) -> Result<(), SendFailed> {
            self.0.send(signal).unwrap();
            Err(SendFailed)
        }
    }
    let (sent, received) = mpsc::channel();
    let (recorder, exporter) =
        Exporter::start_with_timing(ServiceName::new("test").unwrap(), Fails(sent), timing())
            .unwrap();
    for _ in 0..BATCH_SIZE {
        recorder.span(span());
    }
    assert_eq!(
        received.recv_timeout(Duration::from_secs(2)).unwrap(),
        Signal::Traces
    );
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    assert_eq!(received.try_iter().collect::<Vec<_>>(), [Signal::Metrics]);
    assert_eq!(recorder.stats().failed_exports, 2);
}

#[test]
fn dropping_exporter_flushes_and_dropping_recorders_does_not_stop_it() {
    let (sent, received) = mpsc::channel();
    let (recorder, exporter) =
        Exporter::start_with_timing(ServiceName::new("test").unwrap(), Capture(sent), timing())
            .unwrap();
    let other = recorder.clone();
    drop(other);
    assert!(recorder.span(span()));
    drop(exporter);
    assert_eq!(
        received.try_iter().map(|p| p.0).collect::<Vec<_>>(),
        [Signal::Traces, Signal::Metrics]
    );
}

#[test]
fn preparation_keeps_transport_owned_and_can_buffer_before_start() {
    use std::sync::atomic::AtomicUsize;
    struct Owned(Arc<AtomicUsize>);
    impl Drop for Owned {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
    impl Transport for Owned {
        fn send(&mut self, _: Signal, _: &str, _: Instant) -> Result<(), SendFailed> {
            panic!("dropping a prepared exporter must never run transport I/O")
        }
    }
    let dropped = Arc::new(AtomicUsize::new(0));
    let (recorder, pending) = Exporter::prepare(
        ServiceName::new("prepared").unwrap(),
        Owned(dropped.clone()),
    );
    assert!(recorder.span(span()));
    drop(pending);
    assert_eq!(dropped.load(Ordering::SeqCst), 1);
    assert!(!recorder.span(span()));

    let (sent, received) = mpsc::channel();
    let (recorder, pending) =
        Exporter::prepare(ServiceName::new("prepared").unwrap(), Capture(sent));
    assert!(recorder.span(span()));
    assert!(received.try_recv().is_err());
    let exporter = pending.start().unwrap();
    assert_eq!(exporter.shutdown(), Shutdown::Completed);
    let records: Vec<_> = received.try_iter().collect();
    assert!(records.iter().any(|(s, _)| *s == Signal::Traces));
    assert!(records.iter().any(|(s, _)| *s == Signal::Metrics));
}

#[test]
fn polling_receiver_observes_delivery_without_extending_its_deadline() {
    let (sender, receiver) = mpsc::sync_channel(1);
    let worker = thread::spawn(move || {
        thread::sleep(Duration::from_millis(5));
        sender.send(7).unwrap();
    });
    assert_eq!(
        receive_polling(&receiver, Instant::now() + Duration::from_secs(1)),
        Ok(7)
    );
    worker.join().unwrap();
}

#[test]
fn polling_receiver_bounds_empty_wait_and_reports_disconnect() {
    let (sender, receiver) = mpsc::sync_channel::<()>(1);
    let started = Instant::now();
    assert_eq!(
        receive_polling(&receiver, started + Duration::from_millis(10)),
        Err(RecvTimeoutError::Timeout)
    );
    assert!(started.elapsed() < Duration::from_millis(200));
    drop(sender);
    assert_eq!(
        receive_polling(&receiver, Instant::now() + Duration::from_secs(1)),
        Err(RecvTimeoutError::Disconnected)
    );
}
