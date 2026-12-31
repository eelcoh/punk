// The tests written in punk: the `expect!` tests of src/Main.punk (once each) and its
// `simulations` (each with 20 seeds), on a real Postgres. Each run gets its own schema of
// `PUNK_TEST_POSTGRES` (for example `postgres://localhost/memberships`), with the app's tables
// (src/schema.sql) when it first needs them, and the app connects as a role that keeps to their
// policies. Without a test database they say so and pass. `PUNK_ONLY=<part of a name>` runs
// only those tests; a failing simulation names its seed, and `PUNK_SIM_SEED=<seed>` runs only
// that one again.

use punk_server_postgres::testing;

#[test]
fn punk() {
    punk_server::sim::Simulations::new()
        .tables(|run| {
            testing::simulation_with_capabilities(
                &format!("memberships_{run}"),
                memberships::SCHEMA,
                memberships::CAPABILITIES,
            )
        })
        .run()
        .assert_passed();
}
