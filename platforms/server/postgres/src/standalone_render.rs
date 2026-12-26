//! The same query renderer, built without the server host's dependencies.
extern crate self as punk_server;

#[path = "../../host/src/capabilities.rs"]
pub mod capabilities;

mod query_ir;
mod render_query_cli;

fn main() -> Result<(), String> {
    render_query_cli::run()
}
