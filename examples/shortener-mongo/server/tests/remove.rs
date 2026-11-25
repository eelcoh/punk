// Not in ambit's spec: `DELETE /<id>` moves a link from `links` to `removed` with
// `Mongo.transaction!`, so a link is in exactly one of them, whatever fails. Transactions need a
// replica set: `PUNK_TEST_MONGO` as `mongodb://localhost:27017/?replicaSet=rs0`.

use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use ambit_server::Handler;
use ambit_server::http::StatusCode;
use ambit_server_sim::{SeededRandom, SimClock, get, post, request};
use punk_server_mongo::bson::doc;
use punk_server_mongo::{Access, Mongo, testing};

fn setup(name: &str, removed: Access) -> Option<(impl Handler, Arc<Mongo>)> {
    let db = Arc::new(testing::database(
        &format!("punk_shortener_remove_{name}"),
        &[
            (shortener::COLLECTION, Access::ReadWrite),
            (shortener::REMOVED, removed),
        ],
    )?);
    let clock = SimClock::at(UNIX_EPOCH + Duration::from_secs(1_700_000_000));
    let config = shortener::Config {
        base_url: "https://s.test".into(),
        ttl: Duration::from_secs(3600),
    };
    Some((
        shortener::init(clock, SeededRandom::new(1), db.clone(), config),
        db,
    ))
}

fn create(app: &impl Handler, url: &str) -> String {
    let response = app.handle(post("/links", url));
    assert_eq!(response.status(), StatusCode::CREATED);
    let short = String::from_utf8(response.into_body()).unwrap();
    short
        .trim()
        .strip_prefix("https://s.test/")
        .unwrap()
        .to_owned()
}

fn count(db: &Mongo, collection: &str) -> u64 {
    db.collection(collection)
        .count_documents(doc! {})
        .run()
        .unwrap()
}

#[test]
fn a_removed_link_moves_to_removed() {
    let Some((app, db)) = setup("moves", Access::ReadWrite) else {
        return;
    };
    let id = create(&app, "https://example.com/a");
    create(&app, "https://example.com/b");
    let response = app.handle(request("DELETE", &format!("/{id}"), vec![]));
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(count(&db, "links"), 1);
    let kept = db
        .collection("removed")
        .find_one(doc! { "_id": &id })
        .run()
        .unwrap()
        .expect("the link is in removed");
    assert_eq!(kept.get_str("url").unwrap(), "https://example.com/a");
    assert_eq!(
        app.handle(get(&format!("/{id}"))).status(),
        StatusCode::NOT_FOUND
    );
    // Once more: it is gone.
    let again = app.handle(request("DELETE", &format!("/{id}"), vec![]));
    assert_eq!(again.status(), StatusCode::NOT_FOUND);
}

#[test]
fn when_the_second_step_fails_the_first_is_undone() {
    // The app may read `removed`, not write it: the insert fails after the delete went
    // through, and the transaction takes the delete back.
    let Some((app, db)) = setup("undone", Access::Read) else {
        return;
    };
    let id = create(&app, "https://example.com/a");
    let response = app.handle(request("DELETE", &format!("/{id}"), vec![]));
    assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(count(&db, "links"), 1);
    assert_eq!(count(&db, "removed"), 0);
    assert_eq!(
        app.handle(get(&format!("/{id}"))).status(),
        StatusCode::FOUND
    );
}
