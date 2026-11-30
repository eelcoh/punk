// The notes API of the tutorial with users, over HTTP, on a real Postgres: each test gets its
// own schema of `PUNK_TEST_POSTGRES` with the app's table (`../schema.sql`), and the app connects
// as a role that keeps to its policies. Without a test database the tests say so and pass, unless
// `PUNK_REQUIRE_POSTGRES` is set (as in CI). The tests sign their own tokens (HS256) with the key
// the app gets.

use std::time::{Duration, UNIX_EPOCH};

use ambit_server::Handler;
use ambit_server::http::StatusCode;
use ambit_server_sim::{SeededRandom, SimClock, request};
use hmac::{Hmac, KeyInit, Mac};
use punk_server::Settings;
use punk_server_postgres::{Owner, testing};

/// 2023-11-14 22:13:20 UTC, in milliseconds: the time of the notes the tests make.
const NOW: i64 = 1_700_000_000_000;

/// `NOW` in seconds, as tokens have it.
const NOW_S: i64 = NOW / 1000;

/// `NOW` as the JSON of a note has it.
const NOW_ISO: &str = "2023-11-14T22:13:20.000Z";

/// The key that signs the tokens: what `JWT_KEY` is set to.
const KEY: &str = "a test key of at least thirty-two bytes, never a real one";

/// Who issues the tokens, and for whom: `JWT_ISSUER` and `JWT_AUDIENCE`.
const ISSUER: &str = "https://auth.example";
const AUDIENCE: &str = "notes";

fn settings() -> Settings {
    Settings::new()
        .set("JWT_KEY", KEY)
        .set("JWT_ISSUER", ISSUER)
        .set("JWT_AUDIENCE", AUDIENCE)
}

fn app(name: &str, schema: &str) -> Option<(impl Handler, Owner, SimClock)> {
    let (owner, db) = testing::database(&format!("notes_users_{name}"), schema)?;
    let clock = SimClock::at(UNIX_EPOCH + Duration::from_millis(NOW as u64));
    let app = notes::init(clock.clone(), SeededRandom::new(1), db, settings())
        .expect("the settings are there");
    Some((app, owner, clock))
}

fn base64url(bytes: &[u8]) -> String {
    const DIGITS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let n = chunk.iter().fold(0u32, |n, b| (n << 8) | u32::from(*b)) << (8 * (3 - chunk.len()));
        for i in 0..=chunk.len() {
            out.push(DIGITS[(n >> (18 - 6 * i) & 63) as usize] as char);
        }
    }
    out
}

/// A compact HS256 token with these claims, signed with `key`.
fn signed(key: &str, claims: &str) -> String {
    let header = base64url(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload = base64url(claims.as_bytes());
    let input = format!("{header}.{payload}");
    let mut mac = <Hmac<sha2::Sha256> as KeyInit>::new_from_slice(key.as_bytes()).unwrap();
    mac.update(input.as_bytes());
    format!("{input}.{}", base64url(&mac.finalize().into_bytes()))
}

/// A valid token of the user `sub`, for an hour from `NOW`.
fn token(sub: &str) -> String {
    signed(
        KEY,
        &format!(
            r#"{{"iss":"{ISSUER}","aud":"{AUDIENCE}","sub":"{sub}","exp":{}}}"#,
            NOW_S + 3600
        ),
    )
}

/// The request, as the user `ada`.
fn send(app: &impl Handler, method: &str, uri: &str, body: &str) -> (StatusCode, String) {
    send_as(app, "ada", method, uri, body)
}

/// The request, as the user `sub`.
fn send_as(
    app: &impl Handler,
    sub: &str,
    method: &str,
    uri: &str,
    body: &str,
) -> (StatusCode, String) {
    send_with(
        app,
        Some(&format!("Bearer {}", token(sub))),
        method,
        uri,
        body,
    )
}

/// The request, with this `Authorization` header (or none).
fn send_with(
    app: &impl Handler,
    authorization: Option<&str>,
    method: &str,
    uri: &str,
    body: &str,
) -> (StatusCode, String) {
    let mut req = request(method, uri, body.as_bytes().to_vec());
    if let Some(value) = authorization {
        req.headers_mut()
            .insert("authorization", value.parse().unwrap());
    }
    let response = app.handle(req);
    let status = response.status();
    (status, String::from_utf8(response.into_body()).unwrap())
}

/// The id in a note's JSON: `{"id":"0190c3a5-...","title":...}`.
fn id_of(json: &str) -> String {
    let rest = json.strip_prefix(r#"{"id":""#).expect(json);
    rest[..rest.find('"').unwrap()].to_owned()
}

fn create(app: &impl Handler, title: &str, body: &str) -> String {
    let (status, json) = send(
        app,
        "POST",
        "/notes",
        &format!(r#"{{"title": "{title}", "body": "{body}"}}"#),
    );
    assert_eq!(status, StatusCode::CREATED, "{json}");
    json
}

#[test]
fn a_new_note_can_be_read_back() {
    let Some((app, _owner, _)) = app("create", notes::SCHEMA) else {
        return;
    };
    let json = create(&app, "Shopping", "milk, bread");
    let id = id_of(&json);
    assert_eq!(
        json,
        format!(
            r#"{{"id":"{id}","title":"Shopping","body":"milk, bread","created":"{NOW_ISO}","owner":"ada"}}"#
        )
    );
    // The id is a UUID (version 7: it starts with the time).
    assert_eq!(id.len(), 36, "{id}");
    assert_eq!(&id[14..15], "7", "{id}");
    assert!(id.starts_with(&format!("{NOW:012x}")[..8]), "{id}");
    assert_eq!(
        send(&app, "GET", &format!("/notes/{id}"), ""),
        (StatusCode::OK, json)
    );
}

#[test]
fn the_list_is_newest_first() {
    let Some((app, _owner, clock)) = app("list", notes::SCHEMA) else {
        return;
    };
    assert_eq!(
        send(&app, "GET", "/notes", ""),
        (StatusCode::OK, "[]".to_owned())
    );
    let old = create(&app, "Old", "first");
    clock.advance(Duration::from_secs(60));
    let new = create(&app, "New", "second");
    assert_eq!(
        send(&app, "GET", "/notes", ""),
        (StatusCode::OK, format!("[{new},{old}]"))
    );
}

#[test]
fn a_note_can_be_deleted_once() {
    let Some((app, _owner, _)) = app("delete", notes::SCHEMA) else {
        return;
    };
    let id = id_of(&create(&app, "Gone", "soon"));
    let uri = format!("/notes/{id}");
    assert_eq!(send(&app, "DELETE", &uri, "").0, StatusCode::NO_CONTENT);
    assert_eq!(send(&app, "GET", &uri, "").0, StatusCode::NOT_FOUND);
    assert_eq!(send(&app, "DELETE", &uri, "").0, StatusCode::NOT_FOUND);
    // An id that isn't a UUID is no note either.
    assert_eq!(send(&app, "GET", "/notes/n1", "").0, StatusCode::NOT_FOUND);
}

#[test]
fn a_bad_body_is_a_400_that_says_why() {
    let Some((app, _owner, _)) = app("bad", notes::SCHEMA) else {
        return;
    };
    let (status, json) = send(&app, "POST", "/notes", r#"{"title": "no body"}"#);
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(json.starts_with(r#"{"error":"#), "{json}");
}

#[test]
fn writing_needs_a_valid_token() {
    let Some((app, _owner, _)) = app("token", notes::SCHEMA) else {
        return;
    };
    let note = r#"{"title": "Secret plan", "body": "none"}"#;
    let claims = |iss: &str, aud: &str, exp: i64| {
        format!(r#"{{"iss":"{iss}","aud":"{aud}","sub":"eve","exp":{exp}}}"#)
    };
    let wrong_key = signed(
        "another key of at least thirty-two bytes, not the server's",
        &claims(ISSUER, AUDIENCE, NOW_S + 3600),
    );
    let expired = signed(KEY, &claims(ISSUER, AUDIENCE, NOW_S - 1));
    let other_issuer = signed(KEY, &claims("https://evil.example", AUDIENCE, NOW_S + 3600));
    let other_audience = signed(KEY, &claims(ISSUER, "billing", NOW_S + 3600));
    let unsigned = format!(
        "{}.{}.",
        base64url(br#"{"alg":"none","typ":"JWT"}"#),
        base64url(claims(ISSUER, AUDIENCE, NOW_S + 3600).as_bytes())
    );
    for token in [
        None,
        Some("Bearer ".to_owned()),
        Some("Bearer not.a.token".to_owned()),
        Some(token("ada")),
        Some(format!("Bearer {wrong_key}")),
        Some(format!("Bearer {expired}")),
        Some(format!("Bearer {other_issuer}")),
        Some(format!("Bearer {other_audience}")),
        Some(format!("Bearer {unsigned}")),
    ] {
        let (status, json) = send_with(&app, token.as_deref(), "POST", "/notes", note);
        assert_eq!(status, StatusCode::UNAUTHORIZED, "{token:?}");
        assert_eq!(json, r#"{"error":"this needs a valid token"}"#);
    }
    // Reading needs no token, and nothing was written.
    assert_eq!(
        send_with(&app, None, "GET", "/notes", ""),
        (StatusCode::OK, "[]".to_owned())
    );
}

#[test]
fn a_user_removes_only_their_own_notes() {
    let Some((app, _owner, _)) = app("own", notes::SCHEMA) else {
        return;
    };
    let id = id_of(&create(&app, "Ada's", "mine"));
    let uri = format!("/notes/{id}");
    // Bob reads it, but can't remove it: for him there is no such note.
    assert_eq!(send_as(&app, "bob", "GET", &uri, "").0, StatusCode::OK);
    assert_eq!(
        send_as(&app, "bob", "DELETE", &uri, "").0,
        StatusCode::NOT_FOUND
    );
    assert_eq!(
        send_with(&app, None, "DELETE", &uri, "").0,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(send(&app, "GET", &uri, "").0, StatusCode::OK);
    // Ada can.
    assert_eq!(send(&app, "DELETE", &uri, "").0, StatusCode::NO_CONTENT);
    assert_eq!(send(&app, "GET", &uri, "").0, StatusCode::NOT_FOUND);
}

#[test]
fn the_app_does_not_start_without_a_good_key() {
    let Some((_, db)) = testing::database("notes_users_nokey", notes::SCHEMA) else {
        return;
    };
    let db = std::sync::Arc::new(db);
    let clock = SimClock::at(UNIX_EPOCH);
    let Err(bad) = notes::init(
        clock.clone(),
        SeededRandom::new(1),
        db.clone(),
        Settings::new(),
    ) else {
        panic!("the app started without settings");
    };
    assert_eq!(
        bad.problems,
        [
            "JWT_KEY is missing",
            "JWT_ISSUER is missing",
            "JWT_AUDIENCE is missing"
        ]
    );
    let short = settings().set("JWT_KEY", "short");
    let Err(bad) = notes::init(clock, SeededRandom::new(1), db, short) else {
        panic!("the app started with a short JWT_KEY");
    };
    assert_eq!(
        bad.problems,
        ["JWT_KEY should be a key of at least 32 bytes"]
    );
}

/// The migration of the chapter on users: notes made before version 3 of `schema.sql` get the
/// owner "", nobody: everyone reads them, and no user can remove them.
#[test]
fn the_migration_gives_old_notes_no_owner() {
    const OLD: &str = "0190c3a5-7b1e-7cc0-8a3b-2f1e7d6c5b4a";
    let version_2 = notes::SCHEMA.split("-- punk version 3").next().unwrap();
    let Some((app, owner, _)) = app("migrate", version_2) else {
        return;
    };
    owner
        .batch(&format!(
            "INSERT INTO notes (id, title, body, created) VALUES ('{OLD}', 'Before', 'version 2', to_timestamp(0))"
        ))
        .unwrap();
    assert_eq!(owner.migrate(notes::SCHEMA).unwrap(), vec![3]);
    let uri = format!("/notes/{OLD}");
    assert_eq!(
        send(&app, "GET", &uri, ""),
        (
            StatusCode::OK,
            format!(
                r#"{{"id":"{OLD}","title":"Before","body":"version 2","created":"1970-01-01T00:00:00.000Z","owner":""}}"#
            )
        )
    );
    assert_eq!(send(&app, "DELETE", &uri, "").0, StatusCode::NOT_FOUND);
}
