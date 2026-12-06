// The simulations of ../Shortener.punk (its `simulations`), each with 20 seeds. A failure names
// its seed; `PUNK_SIM_SEED=<seed> cargo test --test simulations` runs only that one again.

// The app's archive comes in through the library.
use shortener as _;

#[test]
fn simulations() {
    punk_server::sim::Simulations::new().run().assert_passed();
}
