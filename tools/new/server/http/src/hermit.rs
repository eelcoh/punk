use std::process::ExitCode;

use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use hermit as _;
use punk_server::Settings;

pub fn main() -> ExitCode {
    ambit_server_hermit::init_tracing();
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("@app@: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let port: u16 = std::env::var("PORT")
        .unwrap_or_else(|_| "8080".into())
        .parse()
        .map_err(|error| format!("PORT: {error}"))?;
    let listen = Listen {
        addr: ([0, 0, 0, 0], port).into(),
        threads: 4,
        queue: 64,
    };

    tracing::info!("@app@ listens on http://{}", listen.addr);
    let settings = Settings::from_process(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), HermitRandom::new()?, settings)?;
    ambit_server_hermit::serve(app, listen)?;
    Ok(())
}
