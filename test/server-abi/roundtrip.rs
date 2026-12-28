//! Exercise the server ABI with a compiled app and in-memory capabilities.

use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use ambit_server_sim::{MemKv, SeededRandom, SimClock, get, post};
use punk_server::{
    App, Change, Comparison, Database, DbError, Doc, Documents, Filter, Handler, Order, Rows,
    Search, Settings, Value, thread_live_bytes,
};

// Strong references to every runtime and hosted symbol declared by `platforms/server/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));

fn app() -> App {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    App::new(
        SimClock::at(UNIX_EPOCH),
        SeededRandom::new(1),
        MemKv::new(),
        Settings::new().set(
            "JWT_KEY",
            "a key of at least thirty-two bytes, for the ABI test",
        ),
    )
    .unwrap()
}

fn assert_response(app: &App, path: &str, status: u16, body: &str) {
    let before = thread_live_bytes();
    let response = app.handle(get(path));
    assert_eq!(response.status().as_u16(), status, "{path}: {response:?}");
    assert_eq!(
        response.headers()["x-abi"],
        "a heap-allocated response header value"
    );
    assert_eq!(response.headers()["content-type"], "text/plain");
    assert_eq!(response.into_body(), body.as_bytes(), "{path}");
    assert_eq!(thread_live_bytes(), before, "allocations left after {path}");
}

struct SqlFixture {
    reply: Result<Rows, DbError>,
    calls: Mutex<Vec<(String, Vec<Value>)>>,
}

impl Database for SqlFixture {
    fn run(&self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
        self.calls
            .lock()
            .unwrap()
            .push((sql.to_owned(), params.to_vec()));
        self.reply.clone()
    }
}

#[test]
fn hmac_sha256_input_mac_and_secret_cross_the_abi() {
    let app = app();
    assert_response(&app, "/hmac?good", 200, "verified");
    assert_response(&app, "/hmac?changed", 200, "refused");
    assert_response(&app, "/hmac?short", 200, "refused");
}

#[test]
fn hmac_sha256_signing_crosses_the_abi_and_verifies() {
    let app = app();
    assert_response(&app, "/sign", 200, "signed");
}

#[test]
fn a_short_signing_key_stops_the_app() {
    let error = App::new(
        SimClock::at(UNIX_EPOCH),
        SeededRandom::new(1),
        MemKv::new(),
        Settings::new().set("JWT_KEY", "too short"),
    )
    .err()
    .expect("a short key is refused");
    let message = format!("{error}");
    assert!(
        message.contains("JWT_KEY should be a key of at least 32 bytes"),
        "{message}"
    );
    assert!(!message.contains("too short"), "{message}");
}

#[test]
fn sql_parameters_rows_and_affected_count_cross_the_abi() {
    let input = "label=a-long-request-query-passed-as-a-SQL-parameter";
    let database = Arc::new(SqlFixture {
        reply: Ok(Rows {
            columns: vec!["amount".into(), "label".into()],
            rows: vec![
                vec![
                    Value::Int(-4_294_967_303),
                    Value::Text("a heap-allocated first row".into()),
                ],
                vec![Value::Int(17), Value::Text("second".into())],
            ],
            affected: 4_294_967_299,
        }),
        calls: Mutex::default(),
    });
    let app = app().with_database(database.clone()).unwrap();
    assert_response(
        &app,
        &format!("/sql/rows?{input}"),
        200,
        "a heap-allocated first row:-4294967303|second:17",
    );
    assert_response(&app, &format!("/sql/affected?{input}"), 200, "4294967299");

    let call = (
        "SELECT $1::text AS label, $2::bigint AS amount".into(),
        vec![Value::Text(input.into()), Value::Int(-4_294_967_297)],
    );
    assert_eq!(*database.calls.lock().unwrap(), [call.clone(), call]);
}

#[test]
fn sql_and_transaction_errors_preserve_code_and_message() {
    let app = app()
        .with_database(SqlFixture {
            reply: Err(DbError::new("08001", "SQL error returned by the test host")),
            calls: Mutex::default(),
        })
        .unwrap();
    assert_response(
        &app,
        "/sql/rows",
        503,
        "08001:SQL error returned by the test host",
    );
    assert_response(
        &app,
        "/sql/transaction",
        503,
        "0A000:this database has no transactions",
    );
}

struct DocumentFixture {
    reply: Result<Vec<Doc>, DbError>,
    calls: Mutex<Vec<(String, Search)>>,
}

impl DocumentFixture {
    fn record(&self, collection: &str, search: &Search) {
        self.calls
            .lock()
            .unwrap()
            .push((collection.to_owned(), search.clone()));
    }
}

impl Documents for DocumentFixture {
    fn find(&self, collection: &str, search: &Search) -> Result<Vec<Doc>, DbError> {
        self.record(collection, search);
        self.reply.clone()
    }

    fn count(&self, collection: &str, search: &Search) -> Result<u64, DbError> {
        self.record(collection, search);
        self.reply
            .as_ref()
            .map(|_| 4_294_967_301)
            .map_err(Clone::clone)
    }

    fn insert(&self, _: &str, _: &Doc) -> Result<(), DbError> {
        Err(DbError::new("2", "unexpected insert"))
    }

    fn update(&self, _: &str, _: &Filter, _: &[Change]) -> Result<u64, DbError> {
        Err(DbError::new("2", "unexpected update"))
    }

    fn delete(&self, _: &str, _: &Filter) -> Result<u64, DbError> {
        Err(DbError::new("2", "unexpected delete"))
    }
}

#[test]
fn mongo_search_nested_document_and_count_cross_the_abi() {
    let input = "label=a-long-request-query-passed-as-a-filter-value";
    let documents = Arc::new(DocumentFixture {
        reply: Ok(vec![Doc::Object(vec![
            (
                "details".into(),
                Doc::Object(vec![(
                    "label".into(),
                    Doc::Text("a heap-allocated document label".into()),
                )]),
            ),
            ("amount".into(), Doc::Int(-4_294_967_309)),
        ])]),
        calls: Mutex::default(),
    });
    let app = app().with_documents(documents.clone());
    assert_response(
        &app,
        &format!("/mongo/documents?{input}"),
        200,
        "a heap-allocated document label:-4294967309",
    );
    assert_response(&app, &format!("/mongo/count?{input}"), 200, "4294967301");

    let call = (
        "abi_roundtrip".to_owned(),
        Search {
            filter: Filter::Compare {
                field: "label".into(),
                op: Comparison::Equals,
                value: Doc::Text(input.into()),
            },
            sort: vec![("amount".into(), Order::Descending)],
            skip: 3,
            limit: Some(5),
        },
    );
    let mut count_call = call.clone();
    count_call.1.sort.clear();
    assert_eq!(*documents.calls.lock().unwrap(), [call, count_call]);
}

#[test]
fn mongo_error_preserves_code_and_message() {
    let app = app().with_documents(DocumentFixture {
        reply: Err(DbError::new(
            "11600",
            "Mongo error returned by the test host",
        )),
        calls: Mutex::default(),
    });
    assert_response(
        &app,
        "/mongo/documents",
        503,
        "11600:Mongo error returned by the test host",
    );
}

#[test]
fn http_client_roundtrips_response_and_error() {
    // Default App has NoHttpClient -> returns not_allowed error cleanly.
    let no_client = app();
    let before = thread_live_bytes();
    let res = no_client.handle(get("/http/get"));
    assert_eq!(res.status().as_u16(), 502);
    assert!(
        std::str::from_utf8(res.body())
            .unwrap()
            .starts_with("not_allowed:")
    );
    drop(res);
    assert_eq!(
        thread_live_bytes(),
        before,
        "allocations left after /http/get error"
    );

    // SimHttpClient roundtrips heap-allocated headers and body across the Roc ABI.
    let client = punk_server::SimHttpClient::new();
    client.set_reply(
        "GET",
        "https://api.example.com/hello",
        punk_server::OutboundResponse {
            status: 201,
            headers: vec![(
                "x-upstream".into(),
                "a heap-allocated upstream header value".into(),
            )],
            body: b"a heap-allocated upstream response body".to_vec(),
        },
    );
    let app = app().with_http_client(client);
    assert_response(
        &app,
        "/http/get",
        200,
        "201:x-upstream=a heap-allocated upstream header value:a heap-allocated upstream response body",
    );
}

// --- Simulations (platforms/server/Sim.roc) ------------------------------------------------------

/// The failures of the simulations of Roundtrip.punk with these seeds, by simulation.
fn simulate(seeds: impl IntoIterator<Item = u64>) -> punk_server::sim::Report {
    punk_server::sim::Simulations::new()
        .seeds(seeds)
        .database(|_| {
            Some(SqlFixture {
                reply: Err(DbError::new("08000", "no rows here")),
                calls: Mutex::new(Vec::new()),
            })
        })
        .documents(|_| {
            Some(DocumentFixture {
                reply: Ok(Vec::new()),
                calls: Mutex::new(Vec::new()),
            })
        })
        .run()
}

#[test]
fn a_simulation_controls_the_clock_the_store_and_the_databases() {
    let report = simulate([3]);
    let world = report
        .failures
        .iter()
        .find(|f| f.simulation == "the world")
        .expect("the world reports its two deliberate failures");
    assert_eq!(
        world.problems,
        ["expected \"expected\", got \"actual\"", "it goes on"],
        "only the deliberate failures: the clock, the store and the outages behaved"
    );
    let bad = report
        .failures
        .iter()
        .find(|f| f.simulation == "bad settings")
        .expect("a simulation whose settings don't fit the app fails");
    assert_eq!(bad.problems, ["JWT_KEY is missing"]);
}

#[test]
fn together_interleaves_requests_by_the_seed_and_finds_a_lost_update() {
    let lost_update = |seed: u64| {
        simulate([seed])
            .failures
            .iter()
            .find(|f| f.simulation == "two counts at the same time")
            .map(|f| f.problems.clone())
    };
    let outcomes: Vec<_> = (1..=20).map(lost_update).collect();
    // Some orders lose an increment, some don't.
    assert!(
        outcomes
            .iter()
            .any(|o| o.as_deref() == Some(&["expected \"2\", got \"1\"".to_owned()][..])),
        "{outcomes:?}"
    );
    assert!(outcomes.iter().any(Option::is_none), "{outcomes:?}");
    // The same seed, the same order.
    for seed in 1..=20 {
        assert_eq!(
            lost_update(seed),
            outcomes[seed as usize - 1],
            "seed {seed}"
        );
    }
}

#[test]
fn sim_outside_a_simulation_does_nothing() {
    // In a running server `Sim` is inert: its requests answer 500, and never reach the app.
    let response = app().handle(get("/sim"));
    assert_eq!(response.status().as_u16(), 500);
    assert_eq!(response.into_body(), b"Sim is for simulations\n");
}

/// A request that traps ends with a 500, frees what it allocated, and the app carries on
/// (ADR 0009).
fn assert_trapped(app: &App, path: &str) {
    let before = thread_live_bytes();
    let response = app.handle(get(path));
    assert_eq!(response.status().as_u16(), 500, "{path}: {response:?}");
    assert_eq!(response.into_body(), b"internal error\n", "{path}");
    assert_eq!(thread_live_bytes(), before, "allocations left after {path}");
}

#[test]
fn integer_overflow_ends_only_its_request() {
    let app = app();
    assert_response(&app, "/overflow?0", 200, "9223372036854775807");
    assert_trapped(&app, "/overflow?1");
    assert_response(&app, "/underflow?-1", 200, "-9223372036854775808");
    assert_trapped(&app, "/underflow?-2");
    assert_response(&app, "/times?1", 200, "4611686018427387904");
    assert_trapped(&app, "/times?2");
    // The request's own arguments are freed too: a 1 MiB body the app never reached.
    let before = thread_live_bytes();
    let response = app.handle(post("/overflow?1", vec![b'x'; 1 << 20]));
    assert_eq!(response.status().as_u16(), 500);
    assert_eq!(thread_live_bytes(), before, "the body leaked");
    // The same app, the same thread: still answers.
    assert_response(&app, "/clock", 200, "0");
}

#[test]
fn division_and_min_overflow_end_only_their_request() {
    let app = app();
    assert_response(&app, "/div?2", 200, "3");
    assert_response(&app, "/div-neg?2", 200, "-3");
    assert_response(&app, "/rem?3", 200, "1");
    assert_response(&app, "/rem-neg?3", 200, "-1");
    assert_response(&app, "/rem-min?-1", 200, "0");
    assert_trapped(&app, "/div?0");
    assert_response(&app, "/clock", 200, "0");
    assert_trapped(&app, "/rem?0");
    assert_response(&app, "/clock", 200, "0");
    assert_trapped(&app, "/div-min?-1");
    assert_response(&app, "/clock", 200, "0");
}

#[test]
fn conversion_crash_ends_only_its_request() {
    use std::sync::{Arc, Mutex};
    use tracing::field::{Field, Visit};
    use tracing::span::{Attributes, Id, Record};
    use tracing::{Event, Level, Metadata, Subscriber};

    #[derive(Default)]
    struct Msg(String);
    impl Visit for Msg {
        fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
            if field.name() == "message" {
                self.0 = format!("{value:?}");
            }
        }
    }
    struct Capture(Arc<Mutex<Vec<(Level, String)>>>);
    impl Subscriber for Capture {
        fn enabled(&self, _meta: &Metadata<'_>) -> bool {
            true
        }
        fn new_span(&self, _span: &Attributes<'_>) -> Id {
            Id::from_u64(1)
        }
        fn record(&self, _span: &Id, _values: &Record<'_>) {}
        fn record_follows_from(&self, _span: &Id, _follows: &Id) {}
        fn event(&self, event: &Event<'_>) {
            let mut msg = Msg::default();
            event.record(&mut msg);
            self.0
                .lock()
                .unwrap()
                .push((*event.metadata().level(), msg.0));
        }
        fn enter(&self, _span: &Id) {}
        fn exit(&self, _span: &Id) {}
    }

    let app = app();
    assert_response(&app, "/to-int?42", 200, "42");
    let events = Arc::new(Mutex::new(Vec::new()));
    let subscriber = Capture(Arc::clone(&events));
    tracing::subscriber::with_default(subscriber, || {
        assert_trapped(&app, "/to-int?18446744073709551615");
    });
    let logged = events.lock().unwrap();
    assert!(
        logged.iter().any(|(level, msg)| *level == Level::ERROR
            && msg.contains("the app crashed: integer conversion out of range")),
        "expected crash error log, got: {logged:?}"
    );
    assert!(
        logged
            .iter()
            .all(|(_, msg)| !msg.contains("18446744073709551615")),
        "crash log leaked request value: {logged:?}"
    );
    // Next request on the same app and thread stays healthy.
    assert_response(&app, "/clock", 200, "0");
}

#[test]
fn memory_over_the_request_limit_ends_only_its_request() {
    let app = app()
        .with_capabilities_json(
            r#"{"platform":"server","capabilities":{},"limits":{"request-memory":"1Mi"},"uses":[]}"#,
        )
        .unwrap();
    assert_response(&app, "/repeat?1000", 200, "8000");
    assert_trapped(&app, "/repeat?1000000");
    assert_response(&app, "/repeat?1000", 200, "8000");
}

#[test]
fn trapped_requests_on_many_threads_leave_the_others_alone() {
    let app = std::sync::Arc::new(
        app()
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-memory":"1Mi"},"uses":[]}"#,
            )
            .unwrap(),
    );
    let threads: Vec<_> = (0..8)
        .map(|t| {
            let app = app.clone();
            std::thread::spawn(move || {
                for i in 0..300 {
                    match (i + t) % 4 {
                        0 => assert_trapped(&app, "/overflow?5"),
                        1 => assert_trapped(&app, "/repeat?1000000"),
                        2 => assert_response(&app, "/repeat?100", 200, "800"),
                        _ => assert_response(
                            &app,
                            &format!("/overflow?-{i}"),
                            200,
                            &(i64::MAX - i).to_string(),
                        ),
                    }
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
}

/// A request that hits `request-timeout` ends with `504 Gateway Timeout`, frees what it
/// allocated, and leaves the server healthy (ADR 0010).
fn assert_timed_out(app: &App, path: &str) {
    let before = thread_live_bytes();
    let response = app.handle(get(path));
    assert_eq!(response.status().as_u16(), 504, "{path}: {response:?}");
    assert_eq!(
        response.headers()["content-type"],
        "text/plain; charset=utf-8"
    );
    assert_eq!(response.into_body(), b"request timed out\n", "{path}");
    assert_eq!(thread_live_bytes(), before, "allocations left after {path}");
}

#[test]
fn allocating_loop_times_out_with_504_and_frees_memory() {
    let app = app()
        .with_capabilities_json(
            r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"50ms","request-memory":"16Mi"},"uses":[]}"#,
        )
        .unwrap();
    assert_response(&app, "/spin?5", 200, "160");
    let started = std::time::Instant::now();
    assert_timed_out(&app, "/spin?100000000");
    assert!(
        started.elapsed() < std::time::Duration::from_secs(2),
        "timed-out loop should stop promptly, took {:?}",
        started.elapsed()
    );
    // The same worker thread still handles requests afterwards.
    assert_response(&app, "/spin?5", 200, "160");
}

#[test]
fn finished_slow_query_without_cutoff_delivers_response() {
    struct SlowOkDb;
    impl Database for SlowOkDb {
        fn run(&self, _sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
            std::thread::sleep(std::time::Duration::from_millis(80));
            Ok(Rows {
                columns: vec!["label".into(), "amount".into()],
                rows: vec![vec![Value::Text("done".into()), Value::Int(1)]],
                affected: 0,
            })
        }
    }

    let app = app()
        .with_database(SlowOkDb)
        .unwrap()
        .with_capabilities_json(
            r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"30ms"},"uses":[]}"#,
        )
        .unwrap();
    // ADR 0010: if the handler finishes without hitting a cutoff, deliver its response (and log
    // a warning) instead of discarding completed work as 504.
    assert_response(&app, "/sql/rows?slow", 200, "done:1");
}

#[test]
fn slow_transaction_rolls_back_and_answers_504() {
    use std::sync::atomic::{AtomicBool, Ordering};

    struct TxState {
        committed: AtomicBool,
        rolled_back: AtomicBool,
    }
    struct SlowTxDb(Arc<TxState>);
    struct SlowTx {
        state: Arc<TxState>,
        step: usize,
        finished: bool,
    }
    impl punk_server::Transaction for SlowTx {
        fn run(&mut self, _sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
            self.step += 1;
            if self.step == 1 {
                return Ok(Rows {
                    columns: Vec::new(),
                    rows: Vec::new(),
                    affected: 1,
                });
            }
            std::thread::sleep(std::time::Duration::from_millis(80));
            Err(DbError::new(
                "57014",
                "canceling statement due to statement timeout",
            ))
        }

        fn commit(mut self: Box<Self>) -> Result<(), DbError> {
            self.finished = true;
            self.state.committed.store(true, Ordering::SeqCst);
            Ok(())
        }
    }
    impl Drop for SlowTx {
        fn drop(&mut self) {
            if !self.finished {
                self.state.rolled_back.store(true, Ordering::SeqCst);
            }
        }
    }
    impl Database for SlowTxDb {
        fn run(&self, _sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
            Err(DbError::new("0A000", "expected transaction"))
        }

        fn begin(
            &self,
            _settings: &[(String, String)],
        ) -> Result<Box<dyn punk_server::Transaction>, DbError> {
            Ok(Box::new(SlowTx {
                state: Arc::clone(&self.0),
                step: 0,
                finished: false,
            }))
        }
    }

    let state = Arc::new(TxState {
        committed: AtomicBool::new(false),
        rolled_back: AtomicBool::new(false),
    });
    let app = app()
        .with_database(SlowTxDb(Arc::clone(&state)))
        .unwrap()
        .with_capabilities_json(
            r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"40ms"},"uses":[]}"#,
        )
        .unwrap();
    assert_timed_out(&app, "/sql/tx-two?item");
    assert!(!state.committed.load(Ordering::SeqCst), "must not commit");
    assert!(
        state.rolled_back.load(Ordering::SeqCst),
        "open transaction must roll back on timeout"
    );
}

#[test]
fn timed_out_requests_on_many_threads_leave_others_alone() {
    let app = Arc::new(
        app()
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"30ms"},"uses":[]}"#,
            )
            .unwrap(),
    );
    let threads: Vec<_> = (0..4)
        .map(|t| {
            let app = Arc::clone(&app);
            std::thread::spawn(move || {
                for i in 0..8 {
                    if (i + t) % 2 == 0 {
                        assert_timed_out(&app, "/spin?100000000");
                    } else {
                        assert_response(&app, "/clock", 200, "0");
                    }
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
}

/// One fast request of [`FastWorker`]: its index in the loop, when it started and ended, and
/// its status (and body, when that was not the expected one).
struct FastSample {
    index: usize,
    start: std::time::Instant,
    end: std::time::Instant,
    status: u16,
    body: Option<String>,
}

/// Sends fast requests in a loop on its own thread until it is stopped, recording each one.
///
/// The fast requests go to their own `App` with a generous request timeout over the same
/// database as the slow request, so a slow CI runner can't turn a fast request into a 504 by
/// itself. Isolation is checked by [`FastWorker::assert_not_blocked`]: fast requests must
/// complete while the slow request is still pending (ADR 0010).
struct FastWorker {
    done: Arc<std::sync::atomic::AtomicBool>,
    thread: std::thread::JoinHandle<Vec<FastSample>>,
}

impl FastWorker {
    fn start(app: Arc<App>, path: &'static str, body: &'static str) -> Self {
        use std::sync::atomic::{AtomicBool, Ordering};

        let done = Arc::new(AtomicBool::new(false));
        let worker_done = Arc::clone(&done);
        let thread = std::thread::spawn(move || {
            let mut samples = Vec::new();
            while !worker_done.load(Ordering::Relaxed) || samples.len() < 5 {
                let start = std::time::Instant::now();
                let response = app.handle(get(path));
                let end = std::time::Instant::now();
                let status = response.status().as_u16();
                let got = response.into_body();
                samples.push(FastSample {
                    index: samples.len(),
                    start,
                    end,
                    status,
                    body: (got != body.as_bytes()).then(|| String::from_utf8_lossy(&got).into()),
                });
            }
            samples
        });
        FastWorker { done, thread }
    }

    /// Stops the worker and checks that every fast request succeeded, and that at least one
    /// started and finished while the slow request (`slow_start`..`slow_end`) was pending. A
    /// fast request that waits for the slow one (a shared connection, lock or worker) only
    /// finishes after the slow request has timed out, so it doesn't count.
    fn assert_not_blocked(self, slow_start: std::time::Instant, slow_end: std::time::Instant) {
        self.done.store(true, std::sync::atomic::Ordering::Relaxed);
        let samples = self.thread.join().unwrap();
        let timeline = || {
            samples
                .iter()
                .map(|s| {
                    let at = |t: std::time::Instant| {
                        if t >= slow_start {
                            format!("+{:?}", t - slow_start)
                        } else {
                            format!("-{:?}", slow_start - t)
                        }
                    };
                    format!(
                        "#{} {} {}..{} ({:?}){}",
                        s.index,
                        s.status,
                        at(s.start),
                        at(s.end),
                        s.end - s.start,
                        s.body
                            .as_deref()
                            .map(|b| format!(" body {b:?}"))
                            .unwrap_or_default()
                    )
                })
                .collect::<Vec<_>>()
                .join("\n")
        };
        let slow = slow_end - slow_start;
        assert!(
            samples.iter().all(|s| s.status == 200 && s.body.is_none()),
            "every fast request must succeed (times relative to the slow request's start, \
             which took {slow:?}):\n{}",
            timeline()
        );
        assert!(
            samples
                .iter()
                .any(|s| s.start >= slow_start && s.end <= slow_end),
            "no fast request completed while the slow request was pending ({slow:?}): they \
             waited for it:\n{}",
            timeline()
        );
    }
}

#[test]
fn real_postgres_request_timeout_cancels_slow_query_rolls_back_and_keeps_others_running() {
    let Some((_owner, db)) =
        punk_server_postgres::testing::database("punk_abi_timeout", include_str!("schema.sql"))
    else {
        return;
    };
    let db = Arc::new(db);
    // Open both connections of the pool (it has two) before the slow request starts, so no
    // request pays for connecting while the other one holds a connection.
    {
        let first = db.begin(&[]).unwrap();
        let second = db.begin(&[]).unwrap();
        drop((first, second));
    }
    let fast_app = Arc::new(
        app()
            .with_database(Arc::clone(&db))
            .unwrap()
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"5s"},"uses":[]}"#,
            )
            .unwrap(),
    );
    let app = Arc::new(
        app()
            .with_database(Arc::clone(&db))
            .unwrap()
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"150ms"},"uses":[]}"#,
            )
            .unwrap(),
    );
    let worker = FastWorker::start(fast_app, "/sql/rows?fast", "fast:-4294967297");

    let started = std::time::Instant::now();
    assert_timed_out(&app, "/sql/pg-tx-sleep?rolled-back");
    let ended = std::time::Instant::now();
    let elapsed = ended - started;
    assert!(
        elapsed < std::time::Duration::from_secs(2),
        "slow Postgres transaction should cancel near 150ms, took {elapsed:?}"
    );
    worker.assert_not_blocked(started, ended);

    // The INSERT before pg_sleep(5) must have been rolled back.
    let count = db.run("SELECT COUNT(*) FROM items", &[]).unwrap();
    assert_eq!(count.rows, vec![vec![Value::Int(0)]]);

    // The session statement_timeout must remain at the pool default (30s).
    let timeout = db.run("SHOW statement_timeout", &[]).unwrap();
    assert_eq!(timeout.rows, vec![vec![Value::Text("30s".into())]]);
}

#[test]
fn real_mongo_request_timeout_cancels_slow_query_rolls_back_and_keeps_others_running() {
    use punk_server_mongo::bson::{Document, doc};
    use punk_server_mongo::{Access, testing};

    let Some(db) = testing::database(
        "punk_abi_mongo_timeout",
        &[
            ("timeout_items", Access::ReadWrite),
            ("slow", Access::Read),
            ("abi_roundtrip", Access::ReadWrite),
        ],
    ) else {
        return;
    };
    let db = Arc::new(db);
    // Pre-create `timeout_items` before opening a transaction, seed `abi_roundtrip` for fast
    // concurrent queries, and seed `slow` so a self-$lookup exceeds the 150 ms request timeout.
    db.block_on(db.database().create_collection("timeout_items"))
        .unwrap();
    db.block_on(db.collection("abi_roundtrip").insert_many([
        doc! { "label": "fast", "amount": 1_i64 },
        doc! { "label": "fast", "amount": 2_i64 },
        doc! { "label": "fast", "amount": 3_i64 },
        doc! { "label": "fast", "amount": 4_i64 },
    ]))
    .unwrap();
    let pad = "x".repeat(200);
    let seed: Vec<Document> = (0..3000)
        .map(|i| doc! { "_id": i, "k": 1, "pad": &pad })
        .collect();
    db.block_on(db.collection("slow").insert_many(seed))
        .unwrap();

    let fast_app = Arc::new(
        app()
            .with_documents(Arc::clone(&db))
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"5s"},"uses":[]}"#,
            )
            .unwrap(),
    );
    let app = Arc::new(
        app()
            .with_documents(Arc::clone(&db))
            .with_capabilities_json(
                r#"{"platform":"server","capabilities":{},"limits":{"request-timeout":"150ms"},"uses":[]}"#,
            )
            .unwrap(),
    );
    // One fast request first, so the driver has connected before the slow request starts.
    assert_response(&fast_app, "/mongo/count?fast", 200, "1");
    let worker = FastWorker::start(fast_app, "/mongo/count?fast", "1");

    let started = std::time::Instant::now();
    assert_timed_out(&app, "/mongo/tx-slow?rolled-back");
    let ended = std::time::Instant::now();
    let elapsed = ended - started;
    assert!(
        elapsed < std::time::Duration::from_secs(3),
        "slow Mongo transaction should cancel near 150ms, took {elapsed:?}"
    );
    worker.assert_not_blocked(started, ended);

    // The insert before the slow lookup must have been rolled back.
    let count = db
        .block_on(db.collection("timeout_items").count_documents(doc! {}))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn compiled_app_imports_only_shimmed_host_symbols() {
    use std::collections::BTreeSet;
    use std::process::Command;

    let archive = env!("PUNK_APP_ARCHIVE");
    // POSIX output (`nm -P`): `name type [value size]` per symbol, the same on
    // GNU and Apple `nm` (#373). Apple's `nm -u` prints names only, without the
    // type column, so the undefined symbols are picked by type here instead.
    let output = Command::new("nm")
        .arg("-P")
        .arg(archive)
        .output()
        .expect("run nm -P on compiled libapp.a");
    assert!(
        output.status.success(),
        "nm -P failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let shimmed: BTreeSet<&str> = punk_server::host_entry_symbols().iter().copied().collect();
    let stdout = String::from_utf8(output.stdout).expect("nm utf8");
    let mut imported = BTreeSet::new();
    for line in stdout.lines() {
        let mut parts = line.split_whitespace();
        // A member header (`libapp.a[app.o]:`) has no type column.
        let Some(sym) = parts.next() else {
            continue;
        };
        let Some(kind) = parts.next() else {
            continue;
        };
        if !matches!(kind, "U" | "w") {
            continue;
        }
        // Internal Roc cross-object symbols (`roc__...`) live inside `libapp.a`'s static-data
        // object and are not host calls.
        let sym = sym.strip_prefix('_').unwrap_or(sym);
        if sym.starts_with("roc__") {
            continue;
        }
        imported.insert(sym.to_owned());
        assert!(
            shimmed.contains(sym),
            "compiled Roc app imports host symbol `{sym}` which is missing from HOST_ENTRY_SYMBOLS"
        );
    }
    assert!(
        !imported.is_empty(),
        "parsed no host imports from `nm -P {archive}`; its output format may have changed:\n{stdout}"
    );
    assert!(
        imported.contains("roc_alloc") && imported.contains("roc_crashed"),
        "expected standard runtime imports in libapp.a, found: {imported:?}"
    );
}

#[cfg(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
mod stack_overflow_tests {
    use super::*;
    use std::process::Command;
    use std::sync::atomic::{AtomicBool, Ordering};

    const CHILD_ENV: &str = "PUNK_SERVER_ABI_STACK_CASE";

    struct TxProbeState {
        committed: AtomicBool,
        rolled_back: AtomicBool,
    }
    struct TxProbeDb(Arc<TxProbeState>);
    struct TxProbe {
        state: Arc<TxProbeState>,
        finished: bool,
    }
    impl punk_server::Transaction for TxProbe {
        fn run(&mut self, _sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
            Ok(Rows {
                columns: Vec::new(),
                rows: Vec::new(),
                affected: 1,
            })
        }
        fn commit(mut self: Box<Self>) -> Result<(), DbError> {
            self.finished = true;
            self.state.committed.store(true, Ordering::SeqCst);
            Ok(())
        }
    }
    impl Drop for TxProbe {
        fn drop(&mut self) {
            if !self.finished {
                self.state.rolled_back.store(true, Ordering::SeqCst);
            }
        }
    }
    impl Database for TxProbeDb {
        fn run(&self, _sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
            Err(DbError::new("0A000", "expected transaction"))
        }
        fn begin(
            &self,
            _settings: &[(String, String)],
        ) -> Result<Box<dyn punk_server::Transaction>, DbError> {
            Ok(Box::new(TxProbe {
                state: Arc::clone(&self.0),
                finished: false,
            }))
        }
    }

    fn run_child(case: &str) -> std::process::Output {
        let exe = std::env::current_exe().expect("current_exe");
        Command::new(exe)
            .arg("--exact")
            .arg("stack_overflow_tests::stack_abi_child")
            .arg("--nocapture")
            .env(CHILD_ENV, case)
            .output()
            .expect("spawn stack ABI child")
    }

    #[test]
    fn stack_abi_child() {
        let Ok(case) = std::env::var(CHILD_ENV) else {
            return;
        };
        match case.as_str() {
            "recover_twice_serve_and_rollback" => {
                punk_server::install_request_stacks(1).expect("install 1-slot stack pool");
                let tx_state = Arc::new(TxProbeState {
                    committed: AtomicBool::new(false),
                    rolled_back: AtomicBool::new(false),
                });
                let app = app()
                    .with_database(TxProbeDb(Arc::clone(&tx_state)))
                    .unwrap();
                let deep_body = vec![b'x'; 80_000];
                let shallow_body = vec![b'x'; 10];

                // On one worker, two deep non-tail-recursive requests each return 500 and free
                // all Roc allocations (proving signal mask restoration and altstack reuse).
                for attempt in 1..=2 {
                    let before = thread_live_bytes();
                    let resp = app.handle(post("/recurse", deep_body.clone()));
                    assert_eq!(
                        resp.status().as_u16(),
                        500,
                        "deep /recurse attempt {attempt}: {resp:?}"
                    );
                    assert_eq!(
                        thread_live_bytes(),
                        before,
                        "leaked allocations after deep /recurse attempt {attempt}"
                    );
                }

                // A following shallow request succeeds on the same worker.
                let before = thread_live_bytes();
                let ok = app.handle(post("/recurse", shallow_body.clone()));
                assert_eq!(ok.status().as_u16(), 200, "{ok:?}");
                assert_eq!(ok.into_body(), b"11");
                assert_eq!(thread_live_bytes(), before);

                // A stack overflow inside an open database transaction returns 500, rolls back
                // the transaction, and frees all Roc allocations.
                let before = thread_live_bytes();
                let resp = app.handle(post("/sql/tx-recurse", deep_body));
                assert_eq!(resp.status().as_u16(), 500, "{resp:?}");
                assert_eq!(thread_live_bytes(), before);
                assert!(!tx_state.committed.load(Ordering::SeqCst));
                assert!(tx_state.rolled_back.load(Ordering::SeqCst));

                // Subsequent shallow transaction succeeds and commits on the same worker.
                tx_state.committed.store(false, Ordering::SeqCst);
                tx_state.rolled_back.store(false, Ordering::SeqCst);
                let before = thread_live_bytes();
                let ok_tx = app.handle(post("/sql/tx-recurse", shallow_body));
                assert_eq!(ok_tx.status().as_u16(), 200, "{ok_tx:?}");
                assert_eq!(ok_tx.into_body(), b"11");
                assert_eq!(thread_live_bytes(), before);
                assert!(tx_state.committed.load(Ordering::SeqCst));
                assert!(!tx_state.rolled_back.load(Ordering::SeqCst));
            }
            "pool_one_slot_short" => {
                punk_server::install_request_stacks(1).expect("install 1-slot stack pool");
                let calls = Arc::new(Mutex::new(Vec::new()));
                struct RecordingDb(Arc<Mutex<Vec<String>>>);
                impl Database for RecordingDb {
                    fn run(&self, sql: &str, _params: &[Value]) -> Result<Rows, DbError> {
                        self.0.lock().unwrap().push(sql.to_owned());
                        Ok(Rows {
                            columns: vec!["label".into(), "amount".into()],
                            rows: vec![vec![Value::Text("ok".into()), Value::Int(1)]],
                            affected: 0,
                        })
                    }
                }
                let app = Arc::new(
                    app()
                        .with_database(RecordingDb(Arc::clone(&calls)))
                        .unwrap(),
                );
                // Worker 1 claims the sole slot and serves normally.
                assert_response(&app, "/clock", 200, "0");
                // Worker 2 has no slot: gets 500 and Roc never runs.
                let app2 = Arc::clone(&app);
                let resp = std::thread::spawn(move || app2.handle(get("/sql/rows?blocked")))
                    .join()
                    .unwrap();
                assert_eq!(resp.status().as_u16(), 500, "{resp:?}");
                assert!(
                    calls.lock().unwrap().is_empty(),
                    "Roc handler must not run when worker has no request stack slot"
                );
            }
            other => panic!("unknown stack ABI child case: {other}"),
        }
    }

    #[test]
    fn compiled_app_stack_overflow_recovers_twice_serves_and_rolls_back_tx() {
        let out = run_child("recover_twice_serve_and_rollback");
        assert!(
            out.status.success(),
            "status={:?}\nstdout={}\nstderr={}",
            out.status,
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
    }

    #[test]
    fn pool_one_slot_short_returns_500_without_running_app() {
        let out = run_child("pool_one_slot_short");
        assert!(
            out.status.success(),
            "status={:?}\nstdout={}\nstderr={}",
            out.status,
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
    }
}
