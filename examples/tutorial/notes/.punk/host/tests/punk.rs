// The tests written in punk: the `expect!` tests of ../../src/Main.punk (once each) and its
// `simulations` (each with 20 seeds), on a real Postgres. Each run gets its own schema of
// `PUNK_TEST_POSTGRES`, with the app's tables (../../src/schema.sql) when it first needs them. Without
// a test database they say so and pass, unless `PUNK_REQUIRE_POSTGRES` is set (as in CI).
// `PUNK_ONLY=<part of a name>` runs only those tests.

// ANCHOR: runner
use punk_server_postgres::testing;

#[test]
fn punk() {
    punk_server::sim::Simulations::new()
        .tables(|run| {
            testing::simulation_with_capabilities(
                &format!("notes_{run}"),
                notes::SCHEMA,
                notes::CAPABILITIES,
            )
        })
        .run()
        .assert_passed();
}
// ANCHOR_END: runner

#[test]
fn an_older_notes_app_refuses_the_newer_schema() {
    let Some((owner, _)) = testing::database("notes_rollback", "") else {
        return;
    };
    let v1 = include_str!("../../../../notes-v1/src/schema.sql");
    assert_eq!(owner.migrate(v1).unwrap(), [1]);
    assert_eq!(owner.migrate(notes::SCHEMA).unwrap(), [2]);

    let error = owner.migrate(v1).unwrap_err();
    assert_eq!(error.code, "P0405");
    assert!(
        error
            .message
            .contains("database schema version 2 is newer than this app's version 1"),
        "{}",
        error.message
    );
    assert!(owner.migrate(notes::SCHEMA).unwrap().is_empty());
}
