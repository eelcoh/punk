// The tests written in punk: the `expect!` tests of src/Main.punk (once each) and its
// `simulations` (each with 20 seeds), on a real MongoDB. Each run gets its own database of
// `PUNK_TEST_MONGO` (for example `mongodb://localhost:27017/?replicaSet=rs0`), with the app's
// collections and indexes (`src/mongo.json`) applied and limited to the collections declared in
// `capabilities.json`. Without a test database they say so and pass. `PUNK_ONLY=<part of a name>`
// runs only those tests; a failing simulation names its seed, and `PUNK_SIM_SEED=<seed>` runs only
// that one again.

use punk_server_mongo::testing;

#[test]
fn punk() {
    punk_server::sim::Simulations::new()
        .documents(|run| {
            testing::database_with_capabilities(
                &format!("@crate@_{run}"),
                @crate@::MONGO_SCHEMA,
                @crate@::CAPABILITIES,
            )
        })
        .run()
        .assert_passed();
}
