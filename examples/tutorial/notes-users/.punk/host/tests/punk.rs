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
                &format!("notes_users_{run}"),
                notes::SCHEMA,
                notes::CAPABILITIES,
            )
        })
        .run()
        .assert_passed();
}
// ANCHOR_END: runner
