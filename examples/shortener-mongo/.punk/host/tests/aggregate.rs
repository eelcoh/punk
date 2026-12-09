// Not in ambit's spec: `GET /stats/urls` groups the links by URL (`Mongo.group`), and
// `GET /removed/<id>` finds the links a removed link's URL still has (`Mongo.lookup`).
// Against `PUNK_TEST_MONGO`, as tests/spec.rs; removing needs a replica set (tests/remove.rs).

use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use ambit_server::Handler;
use ambit_server::http::StatusCode;
use ambit_server_sim::{SeededRandom, SimClock, get, post, request};
use punk_server_mongo::{Access, Mongo, testing};

fn setup(name: &str) -> Option<(impl Handler, Arc<Mongo>)> {
    let db = Arc::new(testing::database(
        &format!("punk_shortener_aggregate_{name}"),
        &[
            (shortener::COLLECTION, Access::ReadWrite),
            (shortener::REMOVED, Access::ReadWrite),
        ],
    )?);
    db.apply(shortener::MONGO_SCHEMA).unwrap();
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

fn body(app: &impl Handler, path: &str) -> (StatusCode, String) {
    let response = app.handle(get(path));
    (
        response.status(),
        String::from_utf8(response.into_body()).unwrap(),
    )
}

#[test]
fn urls_with_more_than_one_link() {
    let Some((app, _)) = setup("urls") else {
        return;
    };
    let a1 = create(&app, "https://a.test");
    create(&app, "https://a.test");
    create(&app, "https://a.test");
    let b1 = create(&app, "https://b.test");
    create(&app, "https://b.test");
    create(&app, "https://c.test");
    for id in [&a1, &a1, &b1] {
        assert_eq!(
            app.handle(get(&format!("/{id}"))).status(),
            StatusCode::FOUND
        );
    }
    assert_eq!(
        body(&app, "/stats/urls"),
        (
            StatusCode::OK,
            "https://a.test 3 2\nhttps://b.test 2 1\n".into()
        )
    );
}

#[test]
fn a_removed_link_and_where_its_url_is_now() {
    let Some((app, _)) = setup("lookup") else {
        return;
    };
    let old = create(&app, "https://a.test");
    let new = create(&app, "https://a.test");
    create(&app, "https://b.test");
    let response = app.handle(request("DELETE", &format!("/{old}"), vec![]));
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        body(&app, &format!("/removed/{old}")),
        (
            StatusCode::OK,
            format!("https://a.test\nhttps://s.test/{new}\n")
        )
    );
    assert_eq!(body(&app, "/removed/nothere").0, StatusCode::NOT_FOUND);
}
