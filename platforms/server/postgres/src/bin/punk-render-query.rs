//! Render query IR using the Postgres crate.
use punk_server_postgres::query_ir;

#[path = "../render_query_cli.rs"]
mod render_query_cli;

fn main() -> Result<(), String> {
    render_query_cli::run()
}
