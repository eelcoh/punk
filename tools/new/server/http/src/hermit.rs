use std::process::ExitCode;

use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use hermit as _;
use punk_server::hermit_secrets::HermitSecrets;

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
    let secrets = HermitSecrets::load(false, @crate@::SETTINGS)?;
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
    let settings = secrets.settings(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), HermitRandom::new()?, settings)?;
    // Request stacks with a guard: a stack overflow ends only its request (ADR 0011).
    punk_server::install_request_stacks(listen.threads)?;
    // A graceful stop when the microVM runtime asks for one: new requests get 503, running
    // ones finish, then the guest exits 0 (ADR 0020).
    let app = punk_server::microvm::guest::Draining::new(app).stop_on_shutdown_line()?;
    ambit_server_hermit::serve(app, listen)?;
    Ok(())
}
