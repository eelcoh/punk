//! Against a real Mongo: `PUNK_TEST_MONGO` (as `mongodb://localhost:27017`). Without it these
//! tests say so and pass, unless `PUNK_REQUIRE_MONGO` is set (as in CI).

use super::testing;
use super::*;

#[test]
fn cmap_records_only_completed_checkout_durations() {
    use mongodb::event::cmap::{
        ConnectionCheckedOutEvent, ConnectionCheckoutFailedEvent, ConnectionCheckoutStartedEvent,
    };
    let mut accepted: ConnectionCheckedOutEvent = bson::deserialize_from_document(doc! {}).unwrap();
    accepted.duration = Duration::from_millis(5);
    accepted.connection_id = 42;
    accepted.address = ServerAddress::Tcp {
        host: "private-host".into(),
        port: Some(27017),
    };
    assert_eq!(
        checkout_duration(CmapEvent::ConnectionCheckedOut(accepted)),
        Some(Duration::from_millis(5))
    );
    let mut rejected: ConnectionCheckoutFailedEvent =
        bson::deserialize_from_document(doc! {"reason": "timeout"}).unwrap();
    rejected.duration = Duration::from_millis(7);
    assert_eq!(
        checkout_duration(CmapEvent::ConnectionCheckoutFailed(rejected)),
        Some(Duration::from_millis(7))
    );
    let started: ConnectionCheckoutStartedEvent = bson::deserialize_from_document(doc! {}).unwrap();
    assert_eq!(
        checkout_duration(CmapEvent::ConnectionCheckoutStarted(started)),
        None
    );
}

fn text(s: &str) -> Doc {
    Doc::Text(s.to_owned())
}

fn object(fields: &[(&str, Doc)]) -> Doc {
    Doc::Object(
        fields
            .iter()
            .map(|(k, v)| ((*k).to_owned(), v.clone()))
            .collect(),
    )
}

fn equals(field: &str, value: Doc) -> Filter {
    Filter::Compare {
        field: field.to_owned(),
        op: Comparison::Equals,
        value,
    }
}

fn every() -> Search {
    Search {
        filter: Filter::All(vec![]),
        sort: vec![],
        skip: 0,
        limit: None,
    }
}

fn link(id: &str, url: &str, created: i64) -> Doc {
    object(&[
        ("_id", text(id)),
        ("url", text(url)),
        ("created", Doc::Int(created)),
    ])
}

#[test]
fn documents_go_in_and_come_back() {
    let Some(db) = testing::database("punk_mongo_roundtrip", &[("things", Access::ReadWrite)])
    else {
        return;
    };
    let thing = object(&[
        ("_id", Doc::ObjectId("0123456789abcdef01234567".into())),
        ("name", text("lamp")),
        ("n", Doc::Int(i64::MAX)),
        ("x", Doc::Float(0.25)),
        ("on", Doc::Bool(false)),
        ("none", Doc::Null),
        ("at", Doc::Time(1_700_000_000_123)),
        (
            "tags",
            Doc::List(vec![text("a"), object(&[("b", Doc::Int(1))])]),
        ),
    ]);
    db.insert("things", &thing).unwrap();
    assert_eq!(db.find("things", &every()).unwrap(), vec![thing]);
}

#[test]
fn filters_sort_and_page() {
    let Some(db) = testing::database("punk_mongo_find", &[("links", Access::ReadWrite)]) else {
        return;
    };
    for (i, id) in ["a", "b", "c", "d"].iter().enumerate() {
        db.insert(
            "links",
            &link(id, &format!("https://{id}.test"), i as i64 * 10),
        )
        .unwrap();
    }
    let search = Search {
        filter: Filter::All(vec![
            Filter::Compare {
                field: "created".into(),
                op: Comparison::AtLeast,
                value: Doc::Int(10),
            },
            Filter::Exists {
                field: "url".into(),
                exists: true,
            },
        ]),
        sort: vec![("created".into(), Order::Descending)],
        skip: 1,
        limit: Some(1),
    };
    let found = db.find("links", &search).unwrap();
    assert_eq!(found, vec![link("c", "https://c.test", 20)]);
    assert_eq!(db.count("links", &search).unwrap(), 1);
    let one_of = Search {
        filter: Filter::Compare {
            field: "_id".into(),
            op: Comparison::OneOf,
            value: Doc::List(vec![text("a"), text("d"), text("x")]),
        },
        ..every()
    };
    assert_eq!(db.count("links", &one_of).unwrap(), 2);
    let none = Search {
        filter: Filter::Any(vec![]),
        ..every()
    };
    assert_eq!(db.count("links", &none).unwrap(), 0);
}

#[test]
fn a_value_is_never_an_operator() {
    let Some(db) = testing::database("punk_mongo_injection", &[("links", Access::ReadWrite)])
    else {
        return;
    };
    db.insert("links", &link("a", "https://a.test", 1)).unwrap();
    // What an attacker would send as `{"$ne": ""}`, through the only door there is: a value.
    // punk-server refuses it before it gets here; even so, `$eq` compares it as data.
    let search = Search {
        filter: equals("url", object(&[("$ne", text(""))])),
        ..every()
    };
    assert_eq!(db.find("links", &search).unwrap(), vec![]);
}

#[test]
fn updates_and_deletes_count_what_they_matched() {
    let Some(db) = testing::database("punk_mongo_change", &[("links", Access::ReadWrite)]) else {
        return;
    };
    db.insert("links", &link("a", "https://a.test", 1)).unwrap();
    db.insert("links", &link("b", "https://b.test", 2)).unwrap();
    let changed = db
        .update(
            "links",
            &equals("_id", text("a")),
            &[
                Change::Set("url".into(), text("https://new.test")),
                Change::Increment("visits".into(), 2),
                Change::Unset("created".into()),
            ],
        )
        .unwrap();
    assert_eq!(changed, 1);
    let found = db
        .find(
            "links",
            &Search {
                filter: equals("_id", text("a")),
                ..every()
            },
        )
        .unwrap();
    assert_eq!(
        found,
        vec![object(&[
            ("_id", text("a")),
            ("url", text("https://new.test")),
            ("visits", Doc::Int(2))
        ])]
    );
    assert_eq!(db.delete("links", &Filter::All(vec![])).unwrap(), 2);
}

#[test]
fn a_taken_id_is_11000() {
    let Some(db) = testing::database("punk_mongo_duplicate", &[("links", Access::ReadWrite)])
    else {
        return;
    };
    db.insert("links", &link("a", "https://a.test", 1)).unwrap();
    let e = db
        .insert("links", &link("a", "https://b.test", 2))
        .unwrap_err();
    assert_eq!(e.code, "11000");
}

#[test]
fn only_the_allowed_collections() {
    let Some(db) = testing::database("punk_mongo_access", &[("public", Access::Read)]) else {
        return;
    };
    assert_eq!(db.find("public", &every()).unwrap(), vec![]);
    assert_eq!(
        db.insert("public", &link("a", "x", 1)).unwrap_err().code,
        "13"
    );
    assert_eq!(db.find("secrets", &every()).unwrap_err().code, "13");
}

#[test]
fn no_server_is_6() {
    if std::env::var_os("PUNK_TEST_MONGO").is_none() {
        return;
    }
    let db = Mongo::connect("mongodb://127.0.0.1:1/?serverSelectionTimeoutMS=200", "x")
        .unwrap()
        .allow("links", Access::Read);
    assert_eq!(db.find("links", &every()).unwrap_err().code, "6");
}

#[test]
fn a_server_elsewhere_needs_tls() {
    let tls = |uri: &str| Mongo::connect(uri, "t").unwrap().tls();
    assert!(tls("mongodb://db.example.com/"));
    assert!(tls(
        "mongodb://10.0.0.5:27017,10.0.0.6:27017/?replicaSet=rs"
    ));
    assert!(!tls("mongodb://localhost/"));
    assert!(!tls("mongodb://127.0.0.1:27017/"));
    assert!(!tls("mongodb://db/?tls=false"));
    assert!(tls("mongodb://localhost/?tls=true"));
}

/// TLS against `PUNK_TEST_MONGO_TLS`: a server that requires TLS, with a certificate signed by
/// the authority in `PUNK_TEST_MONGO_CA` (a PEM file). Without them the test says so and passes.
#[test]
fn tls_checks_the_servers_certificate() {
    let (Ok(uri), Ok(ca)) = (
        std::env::var("PUNK_TEST_MONGO_TLS"),
        std::env::var("PUNK_TEST_MONGO_CA"),
    ) else {
        eprintln!("no PUNK_TEST_MONGO_TLS and PUNK_TEST_MONGO_CA: skipping tls");
        return;
    };
    let separator = if uri.contains('?') { "&" } else { "?" };
    let ping = |options: &str| {
        let mongo = Mongo::connect(
            &format!("{uri}{separator}serverSelectionTimeoutMS=2000&{options}"),
            "punk_tls",
        )?;
        mongo
            .block_on(mongo.database().run_command(doc! { "ping": 1 }))
            .map_err(mongo_error)
    };
    // With the authority that signed it.
    ping(&format!("tls=true&tlsCAFile={ca}")).unwrap();
    // With Mozilla's list the test authority is unknown, and without TLS the server says no.
    assert_eq!(ping("tls=true").unwrap_err().code, "6");
    assert_eq!(ping("tls=false").unwrap_err().code, "6");
}

#[test]
fn a_transaction_holds_all_its_changes_or_none() {
    let Some(db) = testing::database("punk_mongo_transaction", &[("links", Access::ReadWrite)])
    else {
        return;
    };
    db.insert("links", &link("a", "https://a.test", 1)).unwrap();
    // A transaction sees its own changes; the rest of the world sees them once it commits.
    let t = db.begin().unwrap();
    t.insert("links", &link("b", "https://b.test", 2)).unwrap();
    assert_eq!(t.count("links", &every()).unwrap(), 2);
    assert_eq!(db.count("links", &every()).unwrap(), 1);
    t.commit().unwrap();
    assert_eq!(db.count("links", &every()).unwrap(), 2);
    // Rolled back, or dropped without a commit: none of its changes.
    let t = db.begin().unwrap();
    assert_eq!(t.delete("links", &equals("_id", text("a"))).unwrap(), 1);
    t.insert("links", &link("c", "https://c.test", 3)).unwrap();
    t.rollback().unwrap();
    let t = db.begin().unwrap();
    t.insert("links", &link("d", "https://d.test", 4)).unwrap();
    drop(t);
    let ids: Vec<Doc> = db
        .find("links", &every())
        .unwrap()
        .into_iter()
        .map(|d| match d {
            Doc::Object(fields) => fields[0].1.clone(),
            other => other,
        })
        .collect();
    assert_eq!(ids, vec![text("a"), text("b")]);
    // A taken `_id` in a transaction is 11000 too, and the collections are still a capability.
    let t = db.begin().unwrap();
    assert_eq!(
        t.insert("links", &link("a", "https://x.test", 5))
            .unwrap_err()
            .code,
        "11000"
    );
    drop(t);
    let t = db.begin().unwrap();
    assert_eq!(t.count("other", &every()).unwrap_err().code, "13");
    assert_eq!(t.begin().err().unwrap().code, "20");
}

fn index_names(db: &Mongo, collection: &str) -> Vec<String> {
    let mut names: Vec<String> = db
        .block_on(db.collection(collection).list_index_names())
        .unwrap();
    names.sort();
    names
}

#[test]
fn mongo_json_makes_and_drops_indexes() {
    let Some(db) = testing::database("punk_mongo_apply", &[("links", Access::ReadWrite)]) else {
        return;
    };
    let first = r#"{
  "collections": [
    {
      "name": "links",
      "indexes": [
        { "keys": ["created"], "unique": false },
        { "keys": ["owner", "url"], "unique": true }
      ]
    }
  ]
}
"#;
    db.apply(first).unwrap();
    assert_eq!(
        index_names(&db, "links"),
        ["_id_", "punk_created", "punk_owner_url_unique"]
    );
    // Once more: nothing changes.
    db.apply(first).unwrap();
    assert_eq!(index_names(&db, "links").len(), 3);
    // The unique index holds.
    let doc = |id: &str| {
        object(&[
            ("_id", text(id)),
            ("owner", text("ann")),
            ("url", text("https://a.test")),
        ])
    };
    db.insert("links", &doc("a")).unwrap();
    assert_eq!(db.insert("links", &doc("b")).unwrap_err().code, "11000");
    // An index the program no longer declares goes; the wiring's own stays.
    db.unique_index("links", "url").unwrap();
    db.apply(r#"{ "collections": [ { "name": "links", "indexes": [ { "keys": ["created"], "unique": false } ] } ] }"#)
        .unwrap();
    assert_eq!(index_names(&db, "links"), ["_id_", "punk_created", "url_1"]);
    // A collection that isn't there yet is made; one the file no longer names loses punk's indexes.
    db.apply(r#"{ "collections": [ { "name": "visits", "indexes": [ { "keys": ["at"], "unique": false } ] } ] }"#)
        .unwrap();
    assert_eq!(index_names(&db, "visits"), ["_id_", "punk_at"]);
    assert_eq!(index_names(&db, "links"), ["_id_", "url_1"]);
    // An index that is there with the same fields counts.
    db.apply(r#"{ "collections": [ { "name": "links", "indexes": [ { "keys": ["url"], "unique": true } ] } ] }"#)
        .unwrap();
    assert_eq!(index_names(&db, "links"), ["_id_", "url_1"]);
}

#[test]
fn a_broken_mongo_json_is_an_error() {
    let Some(db) = testing::database("punk_mongo_apply_bad", &[]) else {
        return;
    };
    for bad in [
        "",
        "{}",
        r#"{ "collections": [ { "name": "$x", "indexes": [] } ] }"#,
        r#"{ "collections": [ { "name": "x", "indexes": [ { "keys": ["$where"], "unique": false } ] } ] }"#,
        r#"{ "collections": [ { "name": "x", "indexes": [ { "keys": [], "unique": false } ] } ] }"#,
        r#"{ "collections": [] } x"#,
    ] {
        assert!(db.apply(bad).is_err(), "{bad}");
    }
}

#[test]
fn mongo_json_sets_and_drops_validators() {
    let Some(db) = testing::database("punk_mongo_validator", &[("links", Access::ReadWrite)])
    else {
        return;
    };
    let with = r#"{
  "collections": [
    {
      "name": "links",
      "indexes": [],
      "validator": {
        "title": "punk",
        "bsonType": "object",
        "required": ["_id", "url", "created"],
        "properties": {
          "_id": { "bsonType": "string" },
          "url": { "bsonType": "string" },
          "created": { "bsonType": ["int", "long"] },
          "owner": { "anyOf": [{ "bsonType": "string" }, { "bsonType": "null" }] }
        }
      }
    }
  ]
}
"#;
    db.apply(with).unwrap();
    db.apply(with).unwrap();
    db.insert("links", &link("a", "https://a.test", 1)).unwrap();
    // A document the decoder couldn't read is refused when it is written.
    let wrong = object(&[
        ("_id", text("b")),
        ("url", Doc::Int(5)),
        ("created", Doc::Int(1)),
    ]);
    assert_eq!(db.insert("links", &wrong).unwrap_err().code, "121");
    let missing = object(&[("_id", text("c")), ("url", text("https://c.test"))]);
    assert_eq!(db.insert("links", &missing).unwrap_err().code, "121");
    assert_eq!(
        db.update(
            "links",
            &equals("_id", text("a")),
            &[Change::Set("owner".into(), Doc::Int(3))]
        )
        .unwrap_err()
        .code,
        "121"
    );
    // Without it in mongo.json, punk's validator goes.
    db.apply(r#"{ "collections": [] }"#).unwrap();
    db.insert("links", &missing).unwrap();
    // A validator with an operator of Mongo's own is no JSON schema.
    assert!(
        db.apply(r#"{ "collections": [ { "name": "links", "indexes": [], "validator": { "$where": "true" } } ] }"#)
            .is_err()
    );
}

#[test]
fn lookups_and_groups() {
    let Some(db) = testing::database(
        "punk_mongo_aggregate",
        &[("links", Access::ReadWrite), ("people", Access::Read)],
    ) else {
        return;
    };
    for (id, owner, visits) in [
        ("a", "ann", 3),
        ("b", "ann", 4),
        ("c", "bob", 1),
        ("d", "cy", 9),
    ] {
        let doc = object(&[
            ("_id", text(id)),
            ("owner", text(owner)),
            ("visits", Doc::Int(visits)),
        ]);
        db.insert("links", &doc).unwrap();
    }
    db.block_on(db.collection("people").insert_many([
        doc! { "_id": "ann", "name": "Ann" },
        doc! { "_id": "bob", "name": "Bob" },
    ]))
    .unwrap();
    let by_owner = Stage::Group {
        key: "owner".into(),
        fields: vec![
            ("links".into(), Accumulator::Count),
            ("visits".into(), Accumulator::Sum("visits".into())),
            ("most".into(), Accumulator::Max("visits".into())),
        ],
    };
    let mut search = every();
    search.sort = vec![("visits".into(), Order::Descending)];
    let groups = db
        .aggregate("links", &search, std::slice::from_ref(&by_owner))
        .unwrap();
    assert_eq!(
        groups,
        vec![
            object(&[
                ("_id", text("cy")),
                ("links", Doc::Int(1)),
                ("visits", Doc::Int(9)),
                ("most", Doc::Int(9))
            ]),
            object(&[
                ("_id", text("ann")),
                ("links", Doc::Int(2)),
                ("visits", Doc::Int(7)),
                ("most", Doc::Int(4))
            ]),
            object(&[
                ("_id", text("bob")),
                ("links", Doc::Int(1)),
                ("visits", Doc::Int(1)),
                ("most", Doc::Int(1))
            ]),
        ]
    );
    assert_eq!(
        db.aggregate_count("links", &every(), &[by_owner]).unwrap(),
        3
    );
    // A lookup: each link with the people whose `_id` is its owner.
    let lookup = Stage::Lookup {
        from: "people".into(),
        local_field: "owner".into(),
        foreign_field: "_id".into(),
        as_field: "person".into(),
    };
    let mut search = Search {
        filter: equals("_id", text("c")),
        ..every()
    };
    let found = db
        .aggregate("links", &search, std::slice::from_ref(&lookup))
        .unwrap();
    assert_eq!(
        found,
        vec![object(&[
            ("_id", text("c")),
            ("owner", text("bob")),
            ("visits", Doc::Int(1)),
            (
                "person",
                Doc::List(vec![object(&[("_id", text("bob")), ("name", text("Bob"))])])
            ),
        ])]
    );
    search.filter = equals("_id", text("d"));
    assert_eq!(db.aggregate_count("links", &search, &[lookup]).unwrap(), 1);
    // The other collection is one the app may read.
    let secret = Stage::Lookup {
        from: "secrets".into(),
        local_field: "owner".into(),
        foreign_field: "_id".into(),
        as_field: "s".into(),
    };
    assert_eq!(
        db.aggregate("links", &every(), &[secret]).unwrap_err().code,
        "13"
    );
    // None at all: count 0.
    let none = Search {
        filter: equals("_id", text("zzz")),
        ..every()
    };
    assert_eq!(db.aggregate_count("links", &none, &[]).unwrap(), 0);
}

#[test]
fn client_side_timeout_cancels_unresponsive_server_within_request_deadline() {
    use std::net::TcpListener;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Instant;

    // A local TCP tarpit: accepts connections and never replies, simulating a stalled Mongo
    // server where server-side maxTimeMS cannot help.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_accept = Arc::clone(&stop);
    let tarpit = std::thread::spawn(move || {
        let mut held = Vec::new();
        while !stop_accept.load(Ordering::Relaxed) {
            if let Ok((stream, _)) = listener.accept() {
                held.push(stream);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        drop(held);
    });

    let db = Mongo::connect(
        &format!("mongodb://127.0.0.1:{port}/?serverSelectionTimeoutMS=5000&connectTimeoutMS=5000"),
        "punk_mongo_tarpit",
    )
    .unwrap()
    .allow("items", Access::ReadWrite);

    let started = Instant::now();
    let err = punk_server::with_request_deadline(Duration::from_millis(100), || {
        db.find("items", &every())
    })
    .unwrap_err();
    let elapsed = started.elapsed();

    stop.store(true, Ordering::Relaxed);
    tarpit.join().unwrap();

    assert_eq!(err.code, "50", "expected timeout code 50, got: {err:?}");
    assert!(
        elapsed < Duration::from_secs(2),
        "client-side timeout should stop near 100ms, took {elapsed:?}"
    );
}

#[test]
fn request_deadline_cancels_slow_mongo_operation_rolls_back_and_keeps_others_running() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Instant;

    let Some(db) = testing::database(
        "punk_mongo_timeout",
        &[
            ("items", Access::ReadWrite),
            ("slow", Access::Read),
            ("fast", Access::ReadWrite),
        ],
    ) else {
        return;
    };
    let db = Arc::new(db);

    // Pre-create `items` before starting a transaction and seed `slow` with enough matching rows
    // that a self-$lookup takes several seconds on Mongo unless cancelled by max_time / timeout.
    db.block_on(db.database().create_collection("items"))
        .unwrap();
    db.insert("fast", &object(&[("_id", text("ok"))])).unwrap();
    let pad = "x".repeat(200);
    let seed: Vec<Document> = (0..3000)
        .map(|i| doc! { "_id": i, "k": 1, "pad": &pad })
        .collect();
    db.block_on(db.collection("slow").insert_many(seed))
        .unwrap();

    let slow_lookup = Stage::Lookup {
        from: "slow".into(),
        local_field: "k".into(),
        foreign_field: "k".into(),
        as_field: "joined".into(),
    };

    // Concurrent fast queries on the same client keep succeeding while the slow one times out.
    let done = Arc::new(AtomicBool::new(false));
    let worker_done = Arc::clone(&done);
    let worker_db = Arc::clone(&db);
    let worker = std::thread::spawn(move || {
        let mut served = 0usize;
        while !worker_done.load(Ordering::Relaxed) || served < 5 {
            assert_eq!(worker_db.count("fast", &every()).unwrap(), 1);
            served += 1;
        }
        served
    });

    let started = Instant::now();
    let err = punk_server::with_request_deadline(Duration::from_millis(120), || {
        let tx = db.begin()?;
        tx.insert("items", &object(&[("_id", text("should-rollback"))]))?;
        let res = tx.aggregate("slow", &every(), std::slice::from_ref(&slow_lookup));
        match res {
            Ok(_) => tx.commit(),
            Err(e) => {
                let _ = tx.rollback();
                Err(e)
            }
        }
    })
    .unwrap_err();
    let elapsed = started.elapsed();

    done.store(true, Ordering::Relaxed);
    let served = worker.join().unwrap();
    assert!(served >= 5, "concurrent fast Mongo queries must succeed");
    assert_eq!(err.code, "50", "expected timeout code 50, got: {err:?}");
    assert!(
        elapsed < Duration::from_secs(3),
        "slow Mongo transaction should cancel near 120ms, took {elapsed:?}"
    );
    // The insert before the slow lookup must have been rolled back.
    assert_eq!(db.count("items", &every()).unwrap(), 0);
}

#[test]
fn allow_from_capabilities_grants_only_declared_collections() {
    let caps =
        r#"{"platform":"server","capabilities":{"mongo":{"collections":["links","items"]}}}"#;
    let db = Mongo::connect("mongodb://localhost:27017", "punk_mongo_caps")
        .unwrap()
        .allow_from_capabilities(caps)
        .unwrap();
    assert_eq!(db.allowed.get("links"), Some(&Access::ReadWrite));
    assert_eq!(db.allowed.get("items"), Some(&Access::ReadWrite));
    assert!(!db.allowed.contains_key("secrets"));
    assert_eq!(db.find("secrets", &every()).unwrap_err().code, "13");

    // Rejects invalid collection names and malformed JSON.
    let bad_name = r#"{"capabilities":{"mongo":{"collections":["system.users"]}}}"#;
    assert!(
        Mongo::connect("mongodb://localhost:27017", "punk_mongo_caps")
            .unwrap()
            .allow_from_capabilities(bad_name)
            .is_err()
    );
    assert!(
        Mongo::connect("mongodb://localhost:27017", "punk_mongo_caps")
            .unwrap()
            .allow_from_capabilities("{")
            .is_err()
    );
}
