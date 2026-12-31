//! Against a real database: `PUNK_TEST_POSTGRES` is its connection string (CI starts one). Without
//! it the tests say so and pass, unless `PUNK_REQUIRE_POSTGRES` is set (as in CI).

use super::*;

/// A pool on a fresh schema of the test database with these tables, or `None` when there is no
/// database.
fn pool(name: &str, tables: &str) -> Option<Postgres> {
    testing::database(&format!("punk_pool_{name}"), tables).map(|(_, db)| db)
}

#[test]
fn parameters_and_columns_have_their_types() {
    let Some(db) = pool(
        "types",
        "CREATE TABLE t (s smallint, i integer, b bigint, r real, d double precision, t text, v varchar(10), f bool, n text)",
    ) else {
        return;
    };
    let insert = "INSERT INTO t VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)";
    let params = [
        Value::Int(-3),
        Value::Int(70_000),
        Value::Int(i64::MAX),
        Value::Float(0.5),
        Value::Float(0.1),
        Value::Text("hé \"quoted\"".into()),
        Value::Text("short".into()),
        Value::Bool(true),
        Value::Null,
    ];
    assert_eq!(db.run(insert, &params).unwrap().affected, 1);
    let rows = db.run("SELECT * FROM t", &[]).unwrap();
    assert_eq!(rows.columns, ["s", "i", "b", "r", "d", "t", "v", "f", "n"]);
    assert_eq!(rows.rows, vec![params.to_vec()]);
    assert_eq!(rows.affected, 1);
}

#[test]
fn nonpositive_take_and_drop_work_in_postgres() {
    let Some(db) = pool(
        "pagination",
        r#"CREATE TABLE notes (note_id text PRIMARY KEY, "user" text NOT NULL)"#,
    ) else {
        return;
    };
    let row = vec![Value::Text("note".into()), Value::Text("ann".into())];
    db.run("INSERT INTO notes VALUES ($1, $2)", &row).unwrap();

    // Both the compiler and the renderer compare against these SQL fixtures
    // before the Postgres driver binds the counts used here.
    let sql = |clause| {
        let encoding = format!(
            r#"{{"version":1,"operation":"select","table":"notes","columns":["note_id","user"],"first":false,"{clause}":1}}"#
        );
        include_str!("../tests/fixtures/query-ir-direct.tsv")
            .lines()
            .filter_map(|line| line.split_once('\t'))
            .find_map(|(ir, sql)| (ir == encoding).then_some(sql))
            .expect("pagination fixture is present")
    };
    let take = sql("limit");
    let drop = sql("offset");
    let run = |sql, count| db.run(sql, &[Value::Int(count)]).unwrap().rows;
    for count in [-1, 0] {
        assert!(run(take, count).is_empty());
        assert_eq!(run(drop, count).as_slice(), std::slice::from_ref(&row));
    }
    assert_eq!(run(take, 1), [row]);
    assert!(run(drop, 1).is_empty());
}

#[test]
fn times_and_uuids_have_their_types() {
    let Some(db) = pool(
        "time_uuid",
        "CREATE TABLE t (at timestamptz, local timestamp, id uuid)",
    ) else {
        return;
    };
    let params = [
        Value::Time(1_764_000_000_123),
        Value::Time(-1),
        Value::Uuid(*b"0123456789abcdef"),
    ];
    db.run("INSERT INTO t VALUES ($1, $2, $3)", &params)
        .unwrap();
    let rows = db.run("SELECT * FROM t", &[]).unwrap();
    assert_eq!(rows.rows, vec![params.to_vec()]);
    // What Postgres makes itself reads the same way.
    let rows = db
        .run(
            "SELECT '2026-11-24T12:00:00.0015Z'::timestamptz AS at, '30313233-3435-3637-3839-616263646566'::uuid AS id",
            &[],
        )
        .unwrap();
    assert_eq!(
        rows.rows,
        vec![vec![
            Value::Time(1_795_521_600_001),
            Value::Uuid(*b"0123456789abcdef")
        ]]
    );
    // Text is not a UUID.
    let e = db
        .run("SELECT * FROM t WHERE id = $1", &[Value::Text("x".into())])
        .unwrap_err();
    assert_eq!(e.code, "42804");
}

#[test]
fn json_and_numeric_have_their_types() {
    let Some(db) = pool(
        "json_numeric",
        "CREATE TABLE t (j jsonb, k json, n numeric, m numeric(10, 2))",
    ) else {
        return;
    };
    let cases = [
        ("0", "0.00"),
        ("-12.5", "-12.50"),
        ("12345678.000123", "12345678.00"),
        ("0.0001", "0.00"),
        ("10000", "10000.00"),
        ("-0.05", "-0.05"),
    ];
    for (n, m) in cases {
        db.run("DELETE FROM t", &[]).unwrap();
        let params = [
            Value::Json(r#"{"a": [1, null]}"#.into()),
            Value::Json(r#"{"b" : true}"#.into()),
            Value::Dec(n.into()),
            Value::Dec(n.into()),
        ];
        db.run("INSERT INTO t VALUES ($1, $2, $3, $4)", &params)
            .unwrap();
        let rows = db.run("SELECT * FROM t", &[]).unwrap();
        assert_eq!(
            rows.rows,
            vec![vec![
                Value::Json(r#"{"a": [1, null]}"#.into()),
                Value::Json(r#"{"b" : true}"#.into()),
                Value::Dec(n.into()),
                Value::Dec(m.into()),
            ]],
            "{n}"
        );
        // Postgres's own text of the number is the same.
        let text = db.run("SELECT n::text AS n FROM t", &[]).unwrap();
        assert_eq!(text.rows, vec![vec![Value::Text(n.into())]]);
    }
    let rows = db.run("SELECT 'NaN'::numeric AS n", &[]).unwrap_err();
    assert!(rows.message.contains("NaN"), "{}", rows.message);
}

#[test]
fn a_wrong_parameter_type_says_what_to_do() {
    let Some(db) = pool("wrong_param", "CREATE TABLE t (n integer)") else {
        return;
    };
    let e = db
        .run("INSERT INTO t VALUES ($1)", &[Value::Text("7".into())])
        .unwrap_err();
    assert_eq!(e.code, "42804");
    assert!(e.message.contains("parameter $1 is int4"), "{}", e.message);
    let e = db
        .run("INSERT INTO t VALUES ($1)", &[Value::Int(1 << 40)])
        .unwrap_err();
    assert_eq!(e.code, "22003");
    let e = db.run("INSERT INTO t VALUES ($1)", &[]).unwrap_err();
    assert_eq!(e.code, "08P01");
}

#[test]
fn an_unknown_column_type_says_how_to_convert_it() {
    let Some(db) = pool("column_type", "") else {
        return;
    };
    let e = db.run("SELECT now()::date AS created", &[]).unwrap_err();
    assert_eq!(e.code, "0A000");
    assert!(e.message.contains("created::text"), "{}", e.message);
    let rows = db
        .run("SELECT extract(epoch from now())::int8 AS created", &[])
        .unwrap();
    assert!(matches!(rows.rows[0][0], Value::Int(n) if n > 1_700_000_000));
}

#[test]
fn errors_carry_the_sqlstate() {
    let Some(db) = pool("errors", "CREATE TABLE t (id text PRIMARY KEY)") else {
        return;
    };
    db.run("INSERT INTO t VALUES ($1)", &[Value::Text("a".into())])
        .unwrap();
    let e = db
        .run("INSERT INTO t VALUES ($1)", &[Value::Text("a".into())])
        .unwrap_err();
    assert_eq!(e.code, "23505");
    assert_eq!(db.run("SELEC 1", &[]).unwrap_err().code, "42601");
    // The connection is still good after an error.
    assert_eq!(
        db.run("SELECT 1 AS one", &[]).unwrap().rows,
        vec![vec![Value::Int(1)]]
    );
}

#[test]
fn the_pool_shares_its_connections() {
    let Some(db) = pool("threads", "CREATE TABLE t (n bigint)") else {
        return;
    };
    let db = std::sync::Arc::new(db);
    let threads: Vec<_> = (0..8)
        .map(|i| {
            let db = db.clone();
            std::thread::spawn(move || {
                for j in 0..20 {
                    db.run("INSERT INTO t VALUES ($1)", &[Value::Int(i * 100 + j)])
                        .unwrap();
                }
            })
        })
        .collect();
    for t in threads {
        t.join().unwrap();
    }
    let rows = db.run("SELECT count(*) AS n FROM t", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Int(160)]]);
    assert!(db.pool.state.lock().unwrap().open <= 2);
}

#[test]
fn no_database_is_an_error_not_a_hang() {
    let db = Postgres::new("host=127.0.0.1 port=1 user=nobody connect_timeout=2", 1).unwrap();
    let e = db.run("SELECT 1", &[]).unwrap_err();
    assert_eq!(e.code, "08000");
    // The failed connection gave its place back.
    assert_eq!(db.pool.state.lock().unwrap().open, 0);
}

#[test]
fn grants_name_the_port_and_the_resolver() {
    let db = Postgres::new("postgres://app@db.internal:6543/links", 1).unwrap();
    assert_eq!(db.grants(), vec![Grant::Connect(6543), Grant::Resolve]);
    let db = Postgres::new("host=127.0.0.1 user=app", 1).unwrap();
    assert_eq!(db.grants(), vec![Grant::Connect(5432)]);
    let db = Postgres::new("host=/cloudsql/proj:reg:inst user=app dbname=app", 1).unwrap();
    assert_eq!(
        db.grants(),
        vec![Grant::UnixSocket(std::path::PathBuf::from(
            "/cloudsql/proj:reg:inst/.s.PGSQL.5432"
        ))]
    );
    let db = Postgres::new(
        "host=/cloudsql/proj:reg:inst port=6543 user=app dbname=app",
        1,
    )
    .unwrap();
    assert_eq!(
        db.grants(),
        vec![Grant::UnixSocket(std::path::PathBuf::from(
            "/cloudsql/proj:reg:inst/.s.PGSQL.6543"
        ))]
    );
}

/// A table with policies as punk makes them: everyone reads the public notes and their own,
/// and writes only their own.
const NOTES: &str = "
    CREATE TABLE notes (id text PRIMARY KEY, owner text NOT NULL, public boolean NOT NULL);
    ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
    ALTER TABLE notes FORCE ROW LEVEL SECURITY;
    CREATE POLICY notes_read ON notes FOR SELECT USING (public OR owner = NULLIF(current_setting('punk.user_id', true), ''));
    CREATE POLICY notes_insert ON notes FOR INSERT WITH CHECK (owner = NULLIF(current_setting('punk.user_id', true), ''));
    INSERT INTO notes VALUES ('a1', 'ann', false), ('a2', 'ann', true), ('b1', 'bob', false);
";

fn as_user(id: &str) -> Vec<(String, String)> {
    vec![("punk.user_id".to_owned(), id.to_owned())]
}

fn ids(db: &Postgres, settings: &[(String, String)]) -> Vec<Value> {
    let rows = db
        .run_as(settings, "SELECT id FROM notes ORDER BY id", &[])
        .unwrap();
    rows.rows.into_iter().map(|mut r| r.remove(0)).collect()
}

fn text(s: &str) -> Value {
    Value::Text(s.to_owned())
}

#[test]
fn policies_see_the_user_of_the_query() {
    let Some(db) = pool("policies", NOTES) else {
        return;
    };
    assert_eq!(ids(&db, &as_user("ann")), [text("a1"), text("a2")]);
    assert_eq!(ids(&db, &as_user("bob")), [text("a2"), text("b1")]);
    // Without a user, only what is public; the setting of the last query is gone.
    assert_eq!(ids(&db, &[]), [text("a2")]);
    // Bob can't write a note of Ann's: the insert policy refuses it, and nothing is written.
    let e = db
        .run_as(
            &as_user("bob"),
            "INSERT INTO notes VALUES ('x', 'ann', false)",
            &[],
        )
        .unwrap_err();
    assert_eq!(e.code, "42501");
    assert_eq!(
        db.run_as(
            &as_user("bob"),
            "INSERT INTO notes VALUES ('b2', 'bob', false)",
            &[]
        )
        .unwrap()
        .affected,
        1
    );
    // There is no update policy: no row can be changed.
    let rows = db
        .run_as(&as_user("ann"), "UPDATE notes SET public = true", &[])
        .unwrap();
    assert_eq!(rows.affected, 0);
}

#[test]
fn sql_that_changes_the_session_is_refused() {
    for sql in [
        "SET punk.user_id = 'ann'",
        "  set role postgres",
        "/* leading comment */ SET punk.user_id = 'ann'",
        "/* nested /* comment */ still comment */ SET ROLE postgres",
        "-- leading line comment\nSET punk.user_id = 'ann'",
        "RESET ALL",
        "DISCARD ALL",
        "DO $$ BEGIN PERFORM 1; END $$",
        "CALL my_proc()",
        "EXECUTE my_stmt",
        "SELECT set_config('punk.user_id', 'ann', false)",
        "SELECT pg_catalog.SET_CONFIG('x', 'y', false)",
        "SELECT \"set_config\"('punk.user_id', 'ann', false)",
        "SELECT U&\"set\\005fconfig\"('punk.user_id', 'ann', false)",
        "SELECT U&\"set!005fconfig\" UESCAPE '!' ('punk.user_id', 'ann', false)",
        "SELECT E'a\\'' , set_config('punk.user_id', 'ann', false) --'",
        "SELECT e'\\\\', set_config('punk.user_id', 'ann', false)",
        "SELECT id FROM notes WHERE id = $1 -- x\rAND set_config('punk.user_id', 'x', true) IS NOT NULL",
    ] {
        assert!(changes_session(sql).is_some(), "{sql}");
    }
    for sql in [
        "UPDATE notes SET public = true",
        "-- set up report\nSELECT id FROM notes",
        "/* do not reset */ SELECT id FROM notes",
        "SELECT id FROM notes WHERE owner = current_setting('punk.user_id', true)",
        "SELECT settings FROM preferences",
        "SELECT 'set_config' FROM notes",
        "SELECT $tag$set_config$tag$ FROM notes",
        "SELECT E'it\\'s set_config' FROM notes",
        "SELECT name FROM notes WHERE name = 'e' OR note = E'\\\\'",
    ] {
        assert_eq!(changes_session(sql), None, "{sql}");
    }
}

#[test]
fn raw_sql_cant_make_later_queries_run_as_a_user() {
    let Some(db) = pool("session", NOTES) else {
        return;
    };
    let e = db
        .run("SELECT set_config('punk.user_id', 'ann', false)", &[])
        .unwrap_err();
    assert_eq!(e.code, "42501");
    assert_eq!(ids(&db, &[]), [text("a2")]);
    let e = db
        .run_as(&as_user("bob"), "SET punk.user_id = 'ann'", &[])
        .unwrap_err();
    assert_eq!(e.code, "42501");
    assert_eq!(ids(&db, &[]), [text("a2")]);
}

#[test]
fn a_failed_query_as_a_user_leaves_the_connection_good() {
    let Some(db) = pool("rollback", NOTES) else {
        return;
    };
    assert!(db.run_as(&as_user("ann"), "SELEC 1", &[]).is_err());
    assert_eq!(ids(&db, &[]), [text("a2")]);
    assert_eq!(ids(&db, &as_user("bob")), [text("a2"), text("b1")]);
}

#[test]
fn a_transaction_commits_all_or_rolls_back_all() {
    let Some(db) = pool("transaction", NOTES) else {
        return;
    };
    // Its queries see each other's changes, and run as its user.
    let mut tx = db.begin(&as_user("bob")).unwrap();
    tx.run("INSERT INTO notes VALUES ('b2', 'bob', false)", &[])
        .unwrap();
    let rows = tx.run("SELECT count(*) FROM notes", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Int(3)]]);
    // Others don't, until it commits.
    assert_eq!(ids(&db, &as_user("bob")), [text("a2"), text("b1")]);
    tx.commit().unwrap();
    assert_eq!(
        ids(&db, &as_user("bob")),
        [text("a2"), text("b1"), text("b2")]
    );
    // Dropped without a commit, nothing of it holds, also after a failed query.
    let mut tx = db.begin(&as_user("bob")).unwrap();
    tx.run("INSERT INTO notes VALUES ('b3', 'bob', false)", &[])
        .unwrap();
    assert!(tx.run("SELEC 1", &[]).is_err());
    drop(tx);
    let mut tx = db.begin(&as_user("bob")).unwrap();
    tx.run("INSERT INTO notes VALUES ('b4', 'bob', false)", &[])
        .unwrap();
    drop(tx);
    assert_eq!(
        ids(&db, &as_user("bob")),
        [text("a2"), text("b1"), text("b2")]
    );
    // The settings end with the transaction.
    assert_eq!(ids(&db, &[]), [text("a2")]);
}

#[test]
fn a_transaction_gives_its_connection_back() {
    let Some(db) = pool("transaction_pool", NOTES) else {
        return;
    };
    // The test pool has 2 connections: many transactions after another don't use them up.
    for _ in 0..5 {
        let tx = db.begin(&as_user("ann")).unwrap();
        drop(tx);
        db.begin(&[]).unwrap().commit().unwrap();
    }
    assert_eq!(ids(&db, &as_user("ann")), [text("a1"), text("a2")]);
    let e = db
        .begin(&[("search_path".to_owned(), "x".to_owned())])
        .err()
        .unwrap();
    assert_eq!(e.code, "42602");
}

#[test]
fn only_punk_settings_can_be_given() {
    let Some(db) = pool("settings", NOTES) else {
        return;
    };
    let e = db
        .run_as(
            &[("role".to_owned(), "postgres".to_owned())],
            "SELECT 1 AS one",
            &[],
        )
        .unwrap_err();
    assert_eq!(e.code, "42602");
}

#[test]
fn a_role_that_skips_row_level_security_is_refused() {
    let Ok(url) = std::env::var("PUNK_TEST_POSTGRES") else {
        return;
    };
    // The test database's own role is a superuser.
    let db = Postgres::new(&url, 1).unwrap();
    let e = db.run("SELECT 1 AS one", &[]).unwrap_err();
    assert_eq!(e.code, "42501");
    assert!(e.message.contains("row-level security"), "{}", e.message);
    assert_eq!(db.pool.state.lock().unwrap().open, 0);
}

const V1: &str = "-- made by punk

-- punk version 1
CREATE TABLE t (id text PRIMARY KEY, n bigint NOT NULL);
";

const V2: &str = "
-- punk version 2
ALTER TABLE t ADD COLUMN m bigint;
UPDATE t SET m = n * 2;
ALTER TABLE t ALTER COLUMN m SET NOT NULL;
";

/// An owner of a fresh schema, with nothing in it.
fn owner(name: &str) -> Option<(Owner, Postgres)> {
    testing::database(&format!("punk_migrate_{name}"), "")
}

#[test]
fn migrate_applies_each_version_once() {
    let Some((owner, db)) = owner("once") else {
        return;
    };
    assert_eq!(owner.migrate(V1).unwrap(), [1]);
    assert_eq!(owner.migrate(V1).unwrap(), Vec::<u32>::new());
    owner.grant(testing::APP_ROLE).unwrap();
    db.run("INSERT INTO t VALUES ('a', 21)", &[]).unwrap();
    // A new version keeps the rows, and computes the new column for them.
    assert_eq!(owner.migrate(&format!("{V1}{V2}")).unwrap(), [2]);
    let rows = db.run("SELECT m FROM t", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Int(42)]]);
    assert_eq!(
        owner.migrate(&format!("{V1}{V2}")).unwrap(),
        Vec::<u32>::new()
    );
}

#[test]
fn migrate_refuses_a_version_that_changed() {
    let Some((owner, _)) = owner("changed") else {
        return;
    };
    owner.migrate(V1).unwrap();
    let e = owner.migrate(&V1.replace("bigint", "integer")).unwrap_err();
    assert_eq!(e.code, "P0405");
    assert!(e.message.contains("version 1"), "{}", e.message);
    // The comment before the first version is no part of it.
    assert!(
        owner
            .migrate(&V1.replace("made by", "made with"))
            .unwrap()
            .is_empty()
    );
}

#[test]
fn a_schema_with_no_versions_refuses_an_existing_version() {
    let Some((owner, _)) = owner("older_empty") else {
        return;
    };
    owner.migrate(V1).unwrap();
    let e = owner.migrate("-- an app with no tables\n").unwrap_err();
    assert_eq!(e.code, "P0405");
    assert!(
        e.message
            .contains("version 1 is newer than this app's version 0")
    );
}

#[test]
fn a_failed_version_changes_nothing() {
    let Some((owner, _)) = owner("failed") else {
        return;
    };
    owner.migrate(V1).unwrap();
    let broken = "\n-- punk version 2\nALTER TABLE t ADD COLUMN m bigint;\nALTER TABLE nothing ADD COLUMN x bigint;\n";
    assert!(owner.migrate(&format!("{V1}{broken}")).is_err());
    // Version 2 was not applied, nor any part of it.
    assert_eq!(owner.migrate(&format!("{V1}{V2}")).unwrap(), [2]);
}

#[test]
fn composite_rekey_failure_preserves_rows_constraints_and_history() {
    let before = include_str!("../../../../examples/memberships/src/schema.sql");
    let after = include_str!("../tests/fixtures/composite-key-change.sql");
    assert!(after.starts_with(before));
    let Some((owner, db)) = testing::database("composite_rekey", before) else {
        return;
    };
    owner
        .batch(
            "INSERT INTO memberships VALUES ('ada', 'team', 'reader'), ('bob', 'team', 'editor')",
        )
        .unwrap();
    assert_eq!(owner.migrate(after).unwrap_err().code, "23505");
    // Both rows and the old pair's identity survive the failed publication.
    for member in ["ada", "bob"] {
        let rows = db
            .run_as(
                &[("punk.user_id".into(), member.into())],
                "SELECT member FROM memberships",
                &[],
            )
            .unwrap();
        assert_eq!(rows.rows, [vec![Value::Text(member.into())]]);
    }
    assert_eq!(owner.migrate(before).unwrap(), Vec::<u32>::new());
    owner
        .batch("INSERT INTO memberships VALUES ('ada', 'team', 'duplicate')")
        .unwrap_err();
    owner
        .batch("DELETE FROM memberships WHERE member = 'bob'")
        .unwrap();
    assert_eq!(owner.migrate(after).unwrap(), [2]);
    assert_eq!(
        owner
            .batch("INSERT INTO memberships VALUES ('bob', 'team', 'duplicate')")
            .unwrap_err()
            .code,
        "23505"
    );
}

#[test]
fn a_null_in_a_new_key_rolls_back_the_whole_version() {
    let before = "-- punk version 1\nCREATE TABLE pairs (a text, b bigint);\n";
    let after = format!(
        "{before}\n-- punk version 2\nALTER TABLE pairs ADD COLUMN changed boolean DEFAULT true;\nALTER TABLE pairs ADD PRIMARY KEY (a, b);\n"
    );
    let Some((owner, db)) = testing::database("composite_null_key", before) else {
        return;
    };
    owner
        .batch("INSERT INTO pairs VALUES ('one', NULL)")
        .unwrap();
    assert_eq!(owner.migrate(&after).unwrap_err().code, "23502");
    assert_eq!(
        db.run("SELECT * FROM pairs", &[]).unwrap().rows,
        [vec![Value::Text("one".into()), Value::Null]]
    );
    assert_eq!(owner.migrate(before).unwrap(), Vec::<u32>::new());
    owner.batch("UPDATE pairs SET b = 1").unwrap();
    assert_eq!(owner.migrate(&after).unwrap(), [2]);
}

#[test]
fn composite_enum_migration_rebuilds_the_declared_check_set() {
    let before = include_str!("../../../../examples/memberships/src/schema.sql");
    let after = include_str!("../tests/fixtures/composite-enum-change.sql");
    assert!(after.starts_with(before));
    let Some((owner, _)) = testing::database("composite_enum_tags", before) else {
        return;
    };
    owner
        .batch("INSERT INTO grants VALUES ('ada', 'team', 'North', 'reader')")
        .unwrap();
    assert_eq!(
        owner
            .batch("INSERT INTO grants VALUES ('ada', 'team', 'East', 'reader')")
            .unwrap_err()
            .code,
        "23514"
    );
    assert_eq!(owner.migrate(after).unwrap(), [2]);
    owner
        .batch("INSERT INTO grants VALUES ('ada', 'team', 'East', 'reader')")
        .unwrap();
    assert_eq!(
        owner
            .batch("INSERT INTO grants VALUES ('ada', 'team', 'Unknown', 'reader')")
            .unwrap_err()
            .code,
        "23514"
    );
}

#[test]
fn versions_count_up_from_one() {
    let Some((owner, _)) = owner("count") else {
        return;
    };
    assert_eq!(
        owner
            .migrate("CREATE TABLE t (n bigint);")
            .unwrap_err()
            .code,
        "P0405"
    );
    assert_eq!(owner.migrate(V2).unwrap_err().code, "P0405");
}

/// TLS against `PUNK_TEST_POSTGRES_TLS`: a server with TLS whose certificate is signed by the
/// authority in `PUNK_TEST_POSTGRES_CA` (a PEM file), for the host name of the URL. Without them
/// the test says so and passes.
#[test]
fn tls_checks_the_servers_certificate() {
    let (Ok(url), Ok(ca)) = (
        std::env::var("PUNK_TEST_POSTGRES_TLS"),
        std::env::var("PUNK_TEST_POSTGRES_CA"),
    ) else {
        eprintln!("no PUNK_TEST_POSTGRES_TLS and PUNK_TEST_POSTGRES_CA: skipping tls");
        return;
    };
    let separator = if url.contains('?') { "&" } else { "?" };
    let with = |options: &str| format!("{url}{separator}{options}");
    // Whether the connection of a pool (as the app's role, which keeps to row-level security)
    // has TLS.
    let ssl = |options: &str| {
        let tls::Settings { mut config, tls } = tls::settings(&with(options))?;
        if config.get_dbname().is_none() {
            let dbname = config.get_user().unwrap_or("postgres").to_owned();
            config.dbname(&dbname);
        }
        config.user(testing::APP_ROLE).password("punk");
        let db = Postgres::with_tls(config, tls, 1);
        let rows = db.run(
            "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()",
            &[],
        )?;
        Ok::<_, DbError>(rows.rows[0][0].clone())
    };
    let setup = Owner::connect(&with(&format!("sslrootcert={ca}"))).unwrap();
    setup
        .batch(&format!(
            "DO $$ BEGIN
                 CREATE ROLE {} LOGIN PASSWORD 'punk';
             EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
             END $$;",
            testing::APP_ROLE
        ))
        .unwrap();

    // With the authority that signed it: TLS, also when only preferred.
    for mode in ["require", "verify-ca", "verify-full", "prefer"] {
        let got = ssl(&format!("sslmode={mode}&sslrootcert={ca}"));
        assert_eq!(got.unwrap(), Value::Bool(true), "sslmode={mode}");
    }

    // The same authority passed as base64-encoded PEM in DATABASE_CA replaces Mozilla's list.
    let ca_pem = std::fs::read(&ca).unwrap();
    let ca_b64 = encode_base64(&ca_pem);
    let ssl_with_ca = |options: &str| {
        let tls::Settings { mut config, tls } =
            tls::settings_with_ca(&with(options), Some(&ca_b64))?;
        if config.get_dbname().is_none() {
            let dbname = config.get_user().unwrap_or("postgres").to_owned();
            config.dbname(&dbname);
        }
        config.user(testing::APP_ROLE).password("punk");
        let db = Postgres::with_tls(config, tls, 1);
        let rows = db.run(
            "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()",
            &[],
        )?;
        Ok::<_, DbError>(rows.rows[0][0].clone())
    };
    for mode in ["require", "verify-ca", "verify-full", "prefer"] {
        let got = ssl_with_ca(&format!("sslmode={mode}"));
        assert_eq!(
            got.unwrap(),
            Value::Bool(true),
            "DATABASE_CA sslmode={mode}"
        );
    }
    assert!(Owner::connect_with_ca(&with("sslmode=verify-full"), Some(&ca_b64)).is_ok());
    let both = Owner::connect_with_ca(&with(&format!("sslrootcert={ca}")), Some(&ca_b64))
        .err()
        .unwrap();
    assert!(both.message.contains("sslrootcert") && both.message.contains("DATABASE_CA"));

    // With Mozilla's list the test authority is unknown: no connection, and the error says why.
    for mode in ["require", "prefer"] {
        let e = ssl(&format!("sslmode={mode}")).unwrap_err();
        assert_eq!(e.code, "08000");
        assert!(e.message.contains("sslrootcert"), "{}", e.message);
        assert!(e.message.contains("DATABASE_CA"), "{}", e.message);
        assert!(Owner::connect(&with(&format!("sslmode={mode}"))).is_err());
    }

    // Without TLS when the connection string says so.
    assert_eq!(ssl("sslmode=disable").unwrap(), Value::Bool(false));
}

/// The fixture uses a Postgres database with `hostssl ... cert`, named
/// smoke_owner and smoke_app roles, and trusted and untrusted client identities.
#[test]
#[cfg(not(target_os = "hermit"))]
fn mutual_tls_authenticates_the_owner_and_the_app() {
    let (Ok(endpoint), Ok(cert_dir)) = (
        std::env::var("PUNK_TEST_POSTGRES_MTLS"),
        std::env::var("PUNK_TEST_POSTGRES_MTLS_CERTS"),
    ) else {
        eprintln!("no PUNK_TEST_POSTGRES_MTLS fixture: skipping mutual TLS integration test");
        return;
    };
    let owner = format!("postgres://smoke_owner@{endpoint}?sslmode=verify-full");
    let app = format!("postgres://smoke_app@{endpoint}?sslmode=verify-full");
    let files = format!(
        "sslrootcert={cert_dir}/ca.pem&sslcert={cert_dir}/client.pem&sslkey={cert_dir}/client.key"
    );
    Owner::connect(&format!("{owner}&{files}"))
        .unwrap()
        .batch("SELECT 1")
        .unwrap();
    let pool = Postgres::new(&format!("{app}&{files}"), 1).unwrap();
    assert_eq!(
        pool.run("SELECT 1::bigint", &[]).unwrap().rows,
        [[Value::Int(1)]]
    );

    let read = |file| encode_base64(&std::fs::read(format!("{cert_dir}/{file}")).unwrap());
    let ca = read("ca.pem");
    let certificate = read("client.pem");
    let key = read("client.key");
    let identity = ClientIdentity {
        certificate: Some(&certificate),
        private_key: Some(&key),
    };
    Owner::connect_with_client_identity(&owner, Some(&ca), identity).unwrap();
    let pool = Postgres::new_with_client_identity(&app, 1, Some(&ca), identity).unwrap();
    assert_eq!(
        pool.run("SELECT 1::bigint", &[]).unwrap().rows,
        [[Value::Int(1)]]
    );

    let bad_cert = read("wrong.pem");
    let bad_key = read("wrong.key");
    let wrong = ClientIdentity {
        certificate: Some(&bad_cert),
        private_key: Some(&bad_key),
    };
    for identity in [ClientIdentity::default(), wrong] {
        let error = Owner::connect_with_client_identity(&owner, Some(&ca), identity)
            .err()
            .expect("owner connected without an authorized client certificate");
        assert!(
            error.message.to_lowercase().contains("certificate")
                || error.message.to_lowercase().contains("unknownca"),
            "{}",
            error.message
        );
        let pool = Postgres::new_with_client_identity(&app, 1, Some(&ca), identity).unwrap();
        assert!(pool.run("SELECT 1", &[]).is_err());
    }
}

pub(crate) fn encode_base64(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

#[test]
fn a_schema_without_tables_has_no_versions() {
    let new_app = std::fs::read_to_string(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../tools/new/server/schema.sql"
    ))
    .unwrap();
    assert_eq!(versions(&new_app).unwrap(), vec![]);
    assert_eq!(
        versions("CREATE TABLE t (x int);").unwrap_err().code,
        "P0405"
    );
}

#[test]
fn statement_timeout_defaults_and_clamping() {
    assert_eq!(statement_timeout_ms(Duration::ZERO), 0);
    assert_eq!(statement_timeout_ms(Duration::from_micros(500)), 1);
    assert_eq!(statement_timeout_ms(Duration::from_millis(250)), 250);
    assert_eq!(statement_timeout_ms(Duration::from_secs(30)), 30_000);
    assert_eq!(
        statement_timeout_ms(Duration::from_secs(u64::MAX)),
        i32::MAX as u64
    );

    let db = Postgres::new("postgres://app@localhost/db", 2).unwrap();
    assert_eq!(db.pool.statement_timeout, Some(DEFAULT_STATEMENT_TIMEOUT));

    let custom = db.with_statement_timeout(Some(Duration::from_secs(5)));
    assert_eq!(custom.pool.statement_timeout, Some(Duration::from_secs(5)));

    let disabled = custom.with_statement_timeout(None);
    assert_eq!(disabled.pool.statement_timeout, None);

    let from_url = Postgres::new(
        "postgres://app@localhost/db?options=-c%20statement_timeout%3D1234",
        2,
    )
    .unwrap();
    assert_eq!(from_url.pool.statement_timeout, None);
}

#[test]
fn slow_query_hits_statement_timeout_and_keeps_connection_usable() {
    let Some(db) = pool("timeout", "") else {
        return;
    };
    let db = db.with_statement_timeout(Some(Duration::from_millis(50)));
    let err = db.run("SELECT pg_sleep(1)::text", &[]).unwrap_err();
    assert_eq!(err.code, "57014", "expected query_canceled, got: {err:?}");
    let rows = db.run("SELECT 1", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Int(1)]]);
}

#[test]
fn request_deadline_cancels_slow_query_rolls_back_and_does_not_leak_session_timeout() {
    let Some(db) = pool("req_timeout", "CREATE TABLE items (name text NOT NULL);") else {
        return;
    };
    let db = std::sync::Arc::new(db);

    // 1. Standalone slow query is bounded by the incoming request deadline via SET LOCAL.
    let started = Instant::now();
    let err = punk_server::with_request_deadline(Duration::from_millis(80), || {
        db.run("SELECT pg_sleep(5)::text", &[])
    })
    .unwrap_err();
    let elapsed = started.elapsed();
    assert_eq!(err.code, "57014", "expected query_canceled, got: {err:?}");
    assert!(
        elapsed < Duration::from_secs(2),
        "standalone slow query overran request deadline: {elapsed:?}"
    );

    // The pooled connection kept its 30s session statement_timeout (SET LOCAL did not leak).
    let rows = db.run("SHOW statement_timeout", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Text("30s".to_owned())]]);

    // 2. Inside a transaction, hitting the deadline rolls back earlier writes while a concurrent
    //    worker on the same pool keeps answering normally.
    let db_fast = std::sync::Arc::clone(&db);
    let fast_worker = std::thread::spawn(move || {
        for _ in 0..5 {
            let rows = db_fast.run("SELECT 1", &[]).unwrap();
            assert_eq!(rows.rows, vec![vec![Value::Int(1)]]);
            std::thread::sleep(Duration::from_millis(20));
        }
    });

    let started = Instant::now();
    let tx_err = punk_server::with_request_deadline(Duration::from_millis(100), || {
        let mut tx = db.begin(&[])?;
        tx.run(
            "INSERT INTO items (name) VALUES ($1)",
            &[Value::Text("temp".into())],
        )?;
        tx.run("SELECT pg_sleep(5)::text", &[])?;
        tx.commit()
    })
    .unwrap_err();
    let elapsed = started.elapsed();
    assert_eq!(
        tx_err.code, "57014",
        "expected query_canceled, got: {tx_err:?}"
    );
    assert!(
        elapsed < Duration::from_secs(2),
        "transactional slow query overran request deadline: {elapsed:?}"
    );
    fast_worker.join().unwrap();

    // The aborted transaction rolled back its INSERT and left the session timeout intact.
    let rows = db.run("SELECT count(*) FROM items", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Int(0)]]);
    let rows = db.run("SHOW statement_timeout", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Text("30s".to_owned())]]);
}

#[test]
fn grant_sql_from_capabilities_grants_only_declared_operations() {
    let caps = std::fs::read_to_string(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../examples/notes/.punk/capabilities.json"
    ))
    .unwrap();
    let sql = grant_sql_from_capabilities("\"public\"", "notes_app", &caps).unwrap();
    assert!(sql.contains("REVOKE SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA \"public\" FROM \"notes_app\";"));
    assert!(sql.contains(
        "GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE \"public\".\"notes\" TO \"notes_app\";"
    ));
    assert!(
        sql.contains(
            "GRANT SELECT, INSERT, UPDATE ON TABLE \"public\".\"people\" TO \"notes_app\";"
        )
    );
    assert!(!sql.contains("DELETE ON TABLE \"public\".\"people\""));
    assert!(sql.contains("ALTER DEFAULT PRIVILEGES IN SCHEMA \"public\" REVOKE SELECT, INSERT, UPDATE, DELETE ON TABLES FROM \"notes_app\";"));

    // An update or delete reads the columns of its WHERE, so it gets SELECT too; insert alone doesn't.
    let write_only = r#"{"platform":"server","capabilities":{"postgres":{"log":["insert"],"jobs":["delete"],"tags":["update","insert"]}}}"#;
    let sql = grant_sql_from_capabilities("\"public\"", "app", write_only).unwrap();
    assert!(sql.contains("GRANT INSERT ON TABLE \"public\".\"log\" TO \"app\";"));
    assert!(sql.contains("GRANT SELECT, DELETE ON TABLE \"public\".\"jobs\" TO \"app\";"));
    assert!(sql.contains("GRANT SELECT, UPDATE, INSERT ON TABLE \"public\".\"tags\" TO \"app\";"));

    let bad =
        r#"{"platform":"server","capabilities":{"postgres":{"notes":["truncate"]}},"uses":{}}"#;
    assert_eq!(
        grant_sql_from_capabilities("\"public\"", "notes_app", bad)
            .unwrap_err()
            .code,
        "P0502"
    );

    let bad_ir = r#"{"platform":"server","capabilities":{"postgres":{"notes":["read"]}},"postgres_query_ir":["{\"version\":2}"]}"#;
    let error = grant_sql_from_capabilities("\"public\"", "notes_app", bad_ir).unwrap_err();
    assert_eq!(error.code, "P0502");
    assert!(
        error
            .to_string()
            .contains("postgres_query_ir[0]: unsupported query IR version 2")
    );

    // An empty `{}` (written by build.rs when capabilities.json is missing) is refused instead
    // of silently revoking every table privilege.
    assert_eq!(
        grant_sql_from_capabilities("\"public\"", "notes_app", "{}")
            .unwrap_err()
            .code,
        "P0502"
    );
}

#[test]
fn grant_from_capabilities_enforces_table_privileges_in_postgres() {
    let Some((owner, db)) = testing::database("cap_grants", NOTES) else {
        return;
    };
    let caps = r#"{
        "platform": "server",
        "capabilities": {
            "postgres": {
                "notes": ["read", "insert"]
            }
        },
        "uses": {}
    }"#;
    owner
        .grant_from_capabilities(testing::APP_ROLE, caps)
        .unwrap();
    // SELECT is allowed; DELETE is refused by Postgres (42501 insufficient_privilege).
    assert!(db.run("SELECT id FROM notes", &[]).is_ok());
    let err = db
        .run_as(&as_user("ann"), "DELETE FROM notes", &[])
        .unwrap_err();
    assert_eq!(err.code, "42501");
}

#[test]
fn grant_from_capabilities_lets_a_filtered_delete_run_and_no_later_table_in() {
    let Some((owner, db)) = testing::database(
        "cap_grants_delete",
        "CREATE TABLE jobs (id text PRIMARY KEY); INSERT INTO jobs VALUES ('j1'), ('j2');",
    ) else {
        return;
    };
    owner
        .grant_from_capabilities(
            testing::APP_ROLE,
            r#"{"platform":"server","capabilities":{"postgres":{"jobs":["delete"]}}}"#,
        )
        .unwrap();
    // A delete with a WHERE reads `id`: it runs because a delete also gives SELECT.
    db.run("DELETE FROM jobs WHERE id = 'j1'", &[]).unwrap();
    // Inserting isn't declared.
    let err = db.run("INSERT INTO jobs VALUES ('j3')", &[]).unwrap_err();
    assert_eq!(err.code, "42501");
    // The default privileges of `grant` are gone: a table made now is closed to the app.
    owner
        .batch("CREATE TABLE later (id text PRIMARY KEY)")
        .unwrap();
    let err = db.run("SELECT id FROM later", &[]).unwrap_err();
    assert_eq!(err.code, "42501");
}

#[test]
fn test_schema_names_stay_out_of_pg_and_within_63_bytes() {
    let long = "a".repeat(70);
    let longer = format!("{long}b");
    let names = [
        testing::schema_name("pg_smoke_e0"),
        testing::schema_name("PG_x"),
        testing::schema_name(&long),
        testing::schema_name(&longer),
        testing::schema_name("notes_e1"),
    ];
    assert_eq!(names[0], "punk_t_pg_smoke_e0");
    assert_eq!(names[1], "punk_t_pg_x");
    assert_eq!(names[4], "punk_t_notes_e1");
    for name in &names {
        assert!(name.starts_with(testing::SCHEMA_PREFIX), "{name}");
        assert!(name.len() <= 63, "{name}");
        assert!(
            name.bytes()
                .all(|b| b == b'_' || b.is_ascii_lowercase() || b.is_ascii_digit()),
            "{name}"
        );
    }
    assert_eq!(names[2].len(), 63);
    let mut unique = names.to_vec();
    unique.sort();
    unique.dedup();
    assert_eq!(unique.len(), names.len(), "{names:?}");
    assert_eq!(testing::schema_name(&long), names[2], "stable");
}

#[test]
#[should_panic(expected = "test schema \"pg-smoke\"")]
fn a_test_schema_name_with_a_dash_is_refused_by_name() {
    testing::schema_name("pg-smoke");
}

#[test]
fn a_pg_prefixed_test_schema_works() {
    let Some((_, db)) = testing::database(
        "pg_smoke_e0",
        "CREATE TABLE things (id text PRIMARY KEY); INSERT INTO things VALUES ('a');",
    ) else {
        return;
    };
    let schema = db.run("SELECT current_schema()::text", &[]).unwrap();
    assert_eq!(
        schema.rows,
        vec![vec![Value::Text("punk_t_pg_smoke_e0".into())]]
    );
    let rows = db.run("SELECT id FROM things", &[]).unwrap();
    assert_eq!(rows.rows, vec![vec![Value::Text("a".into())]]);
}

/// Dropping the owner closes its connection, and returns at once when the close goes through:
/// the server no longer lists the session.
#[test]
fn dropping_the_owner_closes_its_connection() {
    use std::time::Instant;

    let Ok(url) = std::env::var("PUNK_TEST_POSTGRES") else {
        return;
    };
    let owner = Owner::connect(&url).unwrap();
    let pid = owner
        .client()
        .query_one("SELECT pg_backend_pid()", &[])
        .unwrap()
        .get::<_, i32>(0);
    let start = Instant::now();
    drop(owner);
    assert!(start.elapsed() < OWNER_CLOSE_WAIT, "{:?}", start.elapsed());

    let check = Owner::connect(&url).unwrap();
    let gone = (0..50).any(|_| {
        let n: i64 = check
            .client()
            .query_one(
                "SELECT count(*) FROM pg_stat_activity WHERE pid = $1",
                &[&pid],
            )
            .unwrap()
            .get(0);
        n == 0 || {
            std::thread::sleep(Duration::from_millis(100));
            false
        }
    });
    assert!(gone, "the session {pid} is still on the server");
}

/// A close that never ends (#411) holds startup up for `wait` only.
#[test]
fn a_close_that_hangs_is_given_up_on() {
    use std::time::Instant;

    let start = Instant::now();
    assert!(!within(Duration::from_millis(200), || std::thread::sleep(
        Duration::from_secs(60)
    )));
    let took = start.elapsed();
    assert!(
        took >= Duration::from_millis(200) && took < Duration::from_secs(5),
        "{took:?}"
    );
    assert!(within(Duration::from_secs(5), || {}));
}
