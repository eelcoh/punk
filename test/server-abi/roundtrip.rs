//! Exercise the server ABI with a compiled app and in-memory capabilities.

use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use ambit_server_sim::{MemKv, SeededRandom, SimClock, get, post};
use punk_server::{
    App, Change, Comparison, Database, DbError, Doc, Documents, Filter, Handler, Order, Rows,
    Search, Settings, Value, thread_live_bytes,
};

fn app() -> App {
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
    let app = app().with_database(database.clone());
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
    let app = app().with_database(SqlFixture {
        reply: Err(DbError::new("08001", "SQL error returned by the test host")),
        calls: Mutex::default(),
    });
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
