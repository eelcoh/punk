// The simulations of @App@ (`simulations` in ../@App@.punk), each with 20 seeds, on a real
// Postgres: each run gets its own schema of `PUNK_TEST_POSTGRES` with the app's tables. Without a
// test database they say so and pass. A failure names its seed; `PUNK_SIM_SEED=<seed> cargo
// test --test simulations` runs only that one again.

use punk_server_postgres::testing;

#[test]
fn simulations() {
    punk_server::sim::Simulations::new()
        .database(|run| {
            testing::database(&format!("@crate@_{run}"), @crate@::SCHEMA).map(|(_owner, db)| db)
        })
        .run()
        .assert_passed();
}
