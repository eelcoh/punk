//! Render the Postgres query IR from a capabilities manifest on stdin.
use std::io::{self, Read, Write};

use punk_server_postgres::query_ir::render_manifest;

fn main() -> Result<(), String> {
    let mut manifest = String::new();
    io::stdin()
        .read_to_string(&mut manifest)
        .map_err(|error| format!("reading capabilities.json: {error}"))?;
    let queries = render_manifest(&manifest)?;
    let mut output = io::stdout().lock();
    for (encoded, sql) in queries {
        writeln!(output, "{encoded}\t{sql}")
            .map_err(|error| format!("writing rendered queries: {error}"))?;
    }
    output
        .flush()
        .map_err(|error| format!("flushing rendered queries: {error}"))
}
