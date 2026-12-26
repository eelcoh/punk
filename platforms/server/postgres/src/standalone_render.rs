//! The same query renderer, built without the server host's dependencies.
#[allow(dead_code)]
#[path = "../../host/src/capabilities.rs"]
mod capabilities;

use capabilities::Json;

mod query_ir;
mod render_query_cli;

fn main() -> Result<(), String> {
    render_query_cli::run()
}
