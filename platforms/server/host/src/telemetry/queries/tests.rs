use super::super::{ParentMode, Runtime, Telemetry};
use super::*;
use crate::{App, Rows, Settings, Transaction, Value, with_app};
use punk_server_telemetry::ServiceName;
use punk_server_telemetry_runtime::{Exporter, SendFailed, Signal, Transport};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::time::{Duration, Instant, SystemTime};

const IR: &str =
    r#"{"version":1,"operation":"select","table":"private_table","parameters":[{"index":1}]}"#;
const SQL: &str = "SELECT private_column FROM private_table WHERE secret = $1";

#[derive(Clone, Default)]
struct Caps(Arc<AtomicUsize>);
impl Random for Caps {
    fn fill(&self, out: &mut [u8]) {
        out.fill((self.0.fetch_add(1, Ordering::SeqCst) + 1) as u8);
    }
}
impl ambit_caps::Clock for Caps {
    fn now(&self) -> SystemTime {
        SystemTime::UNIX_EPOCH
    }
    fn elapsed(&self) -> Duration {
        Duration::ZERO
    }
}
impl ambit_caps::Kv for Caps {
    fn get(&self, _: &[u8]) -> Result<Option<Vec<u8>>, ambit_caps::KvError> {
        unreachable!()
    }
    fn put(&self, _: &[u8], _: &[u8]) -> Result<(), ambit_caps::KvError> {
        unreachable!()
    }
    fn delete(&self, _: &[u8]) -> Result<(), ambit_caps::KvError> {
        unreachable!()
    }
    fn scan(&self, _: &[u8]) -> Result<Vec<(Vec<u8>, Vec<u8>)>, ambit_caps::KvError> {
        unreachable!()
    }
}
struct Capture(Arc<Mutex<Vec<(Signal, String)>>>);
impl Transport for Capture {
    fn send(&mut self, signal: Signal, json: &str, _: Instant) -> Result<(), SendFailed> {
        self.0.lock().unwrap().push((signal, json.to_owned()));
        Ok(())
    }
}
fn collect(f: impl FnOnce(&Runtime)) -> Vec<Json> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let (recorder, exporter) = Exporter::start(
        ServiceName::new("query-test").unwrap(),
        Capture(sent.clone()),
    )
    .unwrap();
    let runtime = Runtime {
        telemetry: Telemetry::new(recorder.clone()),
        recorder,
        exporter: Some(exporter),
        parent_mode: ParentMode::Link,
    };
    tracing::subscriber::with_default(runtime.telemetry().subscriber(std::io::sink, false), || {
        f(&runtime)
    });
    assert_eq!(runtime.shutdown(), super::super::Shutdown::Completed);
    let mut spans = Vec::new();
    for (signal, json) in sent.lock().unwrap().iter() {
        if *signal != Signal::Traces {
            continue;
        }
        assert!(!json.contains("private"), "private input reached OTLP");
        let root = Json::parse(json).unwrap();
        fn array(node: &Json, name: &str) -> Vec<Json> {
            match node.get(name).unwrap() {
                Json::Array(values) => values.clone(),
                _ => panic!("array"),
            }
        }
        for resource in array(&root, "resourceSpans") {
            for scope in array(&resource, "scopeSpans") {
                spans.extend(array(&scope, "spans"));
            }
        }
    }
    spans
}
fn attribute<'a>(span: &'a Json, key: &str) -> Option<&'a Json> {
    let Json::Array(attrs) = span.get("attributes").unwrap() else {
        panic!("attributes")
    };
    attrs
        .iter()
        .find(|attr| attr.get("key") == Some(&Json::String(key.into())))
        .and_then(|attr| attr.get("value"))
        .and_then(|value| value.get("stringValue"))
}
fn request() -> crate::Request {
    ambit_server::http::Request::builder()
        .uri("/private-user?private-value")
        .body(vec![])
        .unwrap()
}
#[derive(Clone, Default)]
struct Db(Arc<Mutex<Vec<Call>>>);
#[derive(Debug, PartialEq)]
struct Call {
    sql: String,
    params: Vec<Value>,
    transaction: bool,
}
impl crate::Database for Db {
    fn run(&self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
        self.record(sql, params, false)
    }
    fn begin(&self, _: &[(String, String)]) -> Result<Box<dyn Transaction>, DbError> {
        Ok(Box::new(self.clone()))
    }
}
impl Db {
    fn record(&self, sql: &str, params: &[Value], transaction: bool) -> Result<Rows, DbError> {
        self.0.lock().unwrap().push(Call {
            sql: sql.into(),
            params: params.to_vec(),
            transaction,
        });
        Ok(Rows::default())
    }
}
impl Transaction for Db {
    fn run(&mut self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
        self.record(sql, params, true)
    }
    fn commit(self: Box<Self>) -> Result<(), DbError> {
        Ok(())
    }
}

#[test]
fn actual_hosted_queries_share_request_parent_and_shape_id_including_transactions() {
    let db = Db::default();
    let spans = collect(|runtime| {
        let caps = Caps::default();
        let mut app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_database(db.clone())
            .unwrap()
            .with_telemetry(runtime);
        app.query_sql = Arc::new(QuerySql::from([(IR.into(), SQL.into())]));
        let request = app.telemetry.begin(&request(), &caps).unwrap();
        let parent = runtime.telemetry().current_context().unwrap();
        with_app(&app, || {
            for transaction in [false, true] {
                if transaction {
                    assert!(
                        crate::roc_pg_begin(crate::RocList::empty())
                            .code
                            .as_str()
                            .is_empty()
                    );
                }
                let result = crate::roc_pg_run(
                    crate::RocList::empty(),
                    crate::RocList::from_vec(vec![crate::RocCell {
                        text: crate::RocStr::new(if transaction {
                            "private-value-b"
                        } else {
                            "private-value-a"
                        }),
                        kind: crate::database::TEXT,
                    }]),
                    crate::RocStr::new(&format!("punk-query-ir:{IR}")),
                );
                assert!(result.ok);
                assert_eq!(runtime.telemetry().current_context(), Some(parent));
                if transaction {
                    assert!(crate::roc_pg_commit().code.as_str().is_empty());
                }
            }
        });
        assert_eq!(
            caps.0.load(Ordering::SeqCst),
            4,
            "request draws twice, each child once"
        );
        request.finish(200, None);
    });
    assert_eq!(spans.len(), 3);
    let root = spans
        .iter()
        .find(|span| span.get("name") == Some(&Json::String("HTTP request".into())))
        .unwrap();
    let children: Vec<_> = spans
        .iter()
        .filter(|span| attribute(span, "db.system").is_some())
        .collect();
    assert_eq!(children.len(), 2);
    for child in &children {
        assert_eq!(child.get("traceId"), root.get("traceId"));
        assert_eq!(child.get("parentSpanId"), root.get("spanId"));
        assert_eq!(
            attribute(child, "db.system"),
            Some(&Json::String("postgresql".into()))
        );
        assert_eq!(
            attribute(child, "db.operation.name"),
            Some(&Json::String("select".into()))
        );
        assert_ne!(child.get("spanId"), root.get("spanId"));
    }
    assert_ne!(children[0].get("spanId"), children[1].get("spanId"));
    assert_eq!(
        attribute(children[0], "punk.query.id"),
        attribute(children[1], "punk.query.id")
    );
    let calls = db.0.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(
        calls[0],
        Call {
            sql: SQL.into(),
            params: vec![Value::Text("private-value-a".into())],
            transaction: false
        }
    );
    assert_eq!(
        calls[1],
        Call {
            sql: SQL.into(),
            params: vec![Value::Text("private-value-b".into())],
            transaction: true
        }
    );
}

#[test]
fn disabled_and_outside_request_skip_random_and_query_work() {
    let caps = Caps::default();
    assert!(
        begin(
            &Ingress::default(),
            &caps,
            "private-value",
            &QuerySql::new()
        )
        .is_none()
    );
    let spans = collect(|runtime| {
        assert!(
            begin(
                &Ingress::new(runtime),
                &caps,
                "private-value",
                &QuerySql::new()
            )
            .is_none()
        );
    });
    assert_eq!(caps.0.load(Ordering::SeqCst), 0);
    assert!(spans.is_empty());
}

#[test]
fn raw_sql_and_unlisted_ir_have_no_identity_or_sql_attributes() {
    let spans = collect(|runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let request = ingress.begin(&request(), &caps).unwrap();
        for query in [SQL, &format!("punk-query-ir:{IR}")] {
            begin(&ingress, &caps, query, &QuerySql::new())
                .unwrap()
                .finish(Some(&DbError::new("23505", "private-error private-value")));
        }
        request.finish(500, None);
    });
    let children: Vec<_> = spans
        .iter()
        .filter(|span| attribute(span, "db.system").is_some())
        .collect();
    assert_eq!(children.len(), 2);
    for child in children {
        assert!(attribute(child, "punk.query.id").is_none());
        assert_eq!(
            attribute(child, "db.operation.name"),
            Some(&Json::String("other".into()))
        );
        assert_eq!(
            attribute(child, "error.type"),
            Some(&Json::String("database".into()))
        );
    }
}

#[test]
fn cancelled_query_has_fixed_timeout_category_and_nested_context_restores() {
    let spans = collect(|runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let request = ingress.begin(&request(), &caps).unwrap();
        let query = begin(&ingress, &caps, SQL, &QuerySql::new()).unwrap();
        let parent = runtime.telemetry().current_context().unwrap();
        begin(&ingress, &caps, SQL, &QuerySql::new())
            .unwrap()
            .finish(None);
        assert_eq!(runtime.telemetry().current_context(), Some(parent));
        query.finish(Some(&DbError::new("57014", "private-error")));
        request.finish(504, None);
    });
    assert_eq!(spans.len(), 3);
    let timeout = spans
        .iter()
        .find(|span| attribute(span, "error.type") == Some(&Json::String("timeout".into())))
        .unwrap();
    let nested = spans
        .iter()
        .find(|span| span.get("parentSpanId") == timeout.get("spanId"))
        .unwrap();
    assert_eq!(nested.get("traceId"), timeout.get("traceId"));
}

#[test]
fn broken_entropy_is_bounded_and_never_reuses_parent_span_id() {
    struct Broken {
        calls: AtomicUsize,
        byte: u8,
    }
    impl Random for Broken {
        fn fill(&self, bytes: &mut [u8]) {
            self.calls.fetch_add(1, Ordering::SeqCst);
            bytes.fill(self.byte);
        }
    }
    let spans = collect(|runtime| {
        let ingress = Ingress::new(runtime);
        let caps = Caps::default();
        let request = ingress.begin(&request(), &caps).unwrap();
        let parent = runtime.telemetry().current_context();
        for byte in [0, 2] {
            let broken = Broken {
                calls: AtomicUsize::new(0),
                byte,
            };
            assert!(begin(&ingress, &broken, SQL, &QuerySql::new()).is_none());
            assert_eq!(broken.calls.load(Ordering::SeqCst), 4);
            assert_eq!(runtime.telemetry().current_context(), parent);
        }
        request.finish(200, None);
    });
    assert_eq!(spans.len(), 1);
}

#[derive(Clone, Default)]
struct Store {
    calls: Arc<Mutex<Vec<(&'static str, bool)>>>,
    transaction: bool,
    failure: Option<&'static str>,
}
impl Store {
    fn record(&self, operation: &'static str, collection: &str) -> Result<(), DbError> {
        assert_eq!(collection, "private_collection");
        self.calls
            .lock()
            .unwrap()
            .push((operation, self.transaction));
        match self.failure {
            Some(code) => Err(DbError::new(code, "private-error private-value")),
            None => Ok(()),
        }
    }
}
impl crate::Documents for Store {
    fn find(&self, collection: &str, _: &crate::Search) -> Result<Vec<crate::Doc>, DbError> {
        self.record("select", collection).map(|()| vec![])
    }
    fn count(&self, collection: &str, _: &crate::Search) -> Result<u64, DbError> {
        self.record("count", collection).map(|()| 0)
    }
    fn insert(&self, collection: &str, document: &crate::Doc) -> Result<(), DbError> {
        assert_eq!(
            document,
            &crate::Doc::Object(vec![(
                "private_field".into(),
                crate::Doc::Text("private-value".into())
            )])
        );
        self.record("insert", collection)
    }
    fn update(
        &self,
        collection: &str,
        _: &crate::Filter,
        _: &[crate::Change],
    ) -> Result<u64, DbError> {
        self.record("update", collection).map(|()| 0)
    }
    fn delete(&self, collection: &str, _: &crate::Filter) -> Result<u64, DbError> {
        self.record("delete", collection).map(|()| 0)
    }
    fn aggregate(
        &self,
        collection: &str,
        _: &crate::Search,
        _: &[crate::Stage],
    ) -> Result<Vec<crate::Doc>, DbError> {
        self.record("aggregate", collection).map(|()| vec![])
    }
    fn aggregate_count(
        &self,
        collection: &str,
        _: &crate::Search,
        _: &[crate::Stage],
    ) -> Result<u64, DbError> {
        self.record("count", collection).map(|()| 0)
    }
    fn begin(&self) -> Result<Box<dyn crate::DocumentsTransaction>, DbError> {
        Ok(Box::new(Self {
            transaction: true,
            ..self.clone()
        }))
    }
}
impl crate::DocumentsTransaction for Store {
    fn commit(self: Box<Self>) -> Result<(), DbError> {
        Ok(())
    }
    fn rollback(self: Box<Self>) -> Result<(), DbError> {
        Ok(())
    }
}
fn mongo_call(op: u8) -> crate::RocMongo {
    let document = if matches!(op, 3 | 4) {
        crate::roc_nodes(&crate::Doc::Object(vec![(
            "private_field".into(),
            crate::Doc::Text("private-value".into()),
        )]))
    } else {
        crate::RocList::empty()
    };
    crate::roc_mongo_run(
        op,
        crate::RocStr::new("private_collection"),
        crate::RocList::empty(),
        document,
        crate::RocList::empty(),
        0,
        0,
    )
}

#[test]
fn all_hosted_mongo_operations_and_transactions_have_fixed_private_child_spans() {
    let store = Store::default();
    let spans = collect(|runtime| {
        let caps = Caps::default();
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_documents(store.clone())
            .with_telemetry(runtime);
        let request = app.telemetry.begin(&request(), &caps).unwrap();
        let parent = runtime.telemetry().current_context();
        with_app(&app, || {
            for transaction in [false, true] {
                if transaction {
                    assert!(crate::roc_mongo_begin().code.as_str().is_empty());
                }
                for op in 1..=8 {
                    assert!(mongo_call(op).ok);
                    assert_eq!(runtime.telemetry().current_context(), parent);
                }
                if transaction {
                    assert!(crate::roc_mongo_commit().code.as_str().is_empty());
                }
            }
        });
        request.finish(200, None);
    });
    assert_eq!(spans.len(), 17);
    let root = spans
        .iter()
        .find(|span| span.get("name") == Some(&Json::String("HTTP request".into())))
        .unwrap();
    let children: Vec<_> = spans
        .iter()
        .filter(|span| attribute(span, "db.system").is_some())
        .collect();
    let expected = [
        "select",
        "count",
        "insert",
        "insert",
        "update",
        "delete",
        "aggregate",
        "count",
    ];
    let calls = store.calls.lock().unwrap();
    assert_eq!(calls.len(), 16);
    for (i, child) in children.iter().enumerate() {
        assert_eq!(child.get("traceId"), root.get("traceId"));
        assert_eq!(child.get("parentSpanId"), root.get("spanId"));
        assert_eq!(
            attribute(child, "db.system"),
            Some(&Json::String("mongodb".into()))
        );
        assert_eq!(
            attribute(child, "db.operation.name"),
            Some(&Json::String(expected[i % 8].into()))
        );
        assert!(attribute(child, "punk.query.id").is_none());
        assert!(attribute(child, "error.type").is_none());
        assert_eq!(calls[i], (expected[i % 8], i >= 8));
    }
    let ids: std::collections::HashSet<_> = children
        .iter()
        .map(|span| format!("{:?}", span.get("spanId")))
        .collect();
    assert_eq!(ids.len(), 16);
}

#[test]
fn mongo_duplicate_if_new_is_success_and_failures_are_fixed_categories() {
    let spans = collect(|runtime| {
        let caps = Caps::default();
        let ingress = Ingress::new(runtime);
        let request = ingress.begin(&request(), &caps).unwrap();
        for (code, op, ok) in [("11000", 4, true), ("11000", 3, false), ("50", 1, false)] {
            let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
                .unwrap()
                .with_documents(Store {
                    failure: Some(code),
                    ..Store::default()
                })
                .with_telemetry(runtime);
            with_app(&app, || {
                assert_eq!(mongo_call(op).ok, ok);
            });
        }
        let app = App::new(caps.clone(), caps.clone(), caps.clone(), Settings::new())
            .unwrap()
            .with_telemetry(runtime);
        with_app(&app, || {
            assert!(!mongo_call(255).ok);
        });
        request.finish(503, None);
    });
    let children: Vec<_> = spans
        .iter()
        .filter(|span| attribute(span, "db.system").is_some())
        .collect();
    assert_eq!(children.len(), 4);
    assert!(attribute(children[0], "error.type").is_none());
    for (child, failure) in children[1..]
        .iter()
        .zip(["database", "timeout", "database"])
    {
        assert_eq!(
            attribute(child, "error.type"),
            Some(&Json::String(failure.into()))
        );
    }
    assert_eq!(
        attribute(children[3], "db.operation.name"),
        Some(&Json::String("other".into()))
    );
}

#[test]
fn mongo_disabled_and_outside_request_skip_random() {
    let caps = Caps::default();
    assert!(begin_mongo(&Ingress::default(), &caps, 255).is_none());
    let spans = collect(|runtime| {
        assert!(begin_mongo(&Ingress::new(runtime), &caps, 255).is_none());
    });
    assert!(spans.is_empty());
    assert_eq!(caps.0.load(Ordering::SeqCst), 0);
}
