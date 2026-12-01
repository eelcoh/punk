// The simulations of ../Notes.punk (its `simulations`), each with 20 seeds, on a real Postgres:
// each run gets its own schema of `PUNK_TEST_POSTGRES` with the app's table. Without a test
// database they say so and pass, unless `PUNK_REQUIRE_POSTGRES` is set (as in CI).

// ANCHOR: runner
use punk_server_postgres::testing;

#[test]
fn simulations() {
    punk_server::sim::Simulations::new()
        .database(|run| testing::database(&format!("notes_{run}"), notes::SCHEMA).map(|(_, db)| db))
        .run()
        .assert_passed();
}
// ANCHOR_END: runner
