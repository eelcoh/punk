// The app crate links the compiled punk code used by the simulation runner.
use @crate@ as _;

#[test]
fn punk() {
    punk_server::sim::Simulations::new().run().assert_passed();
}
