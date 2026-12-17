use std::process::ExitCode;
use std::time::Duration;

use ::hermit as _;
use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use punk_server::hermit_secrets::HermitSecrets;
use punk_server_mongo::{Access, Mongo};

pub fn main() -> ExitCode {
    ambit_server_hermit::init_tracing();
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("punk-shortener-mongo: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let secrets = HermitSecrets::load(true, &[])?;
    let url = secrets.require("MONGO_URL")?;
    let database = std::env::var("MONGO_DATABASE").unwrap_or_else(|_| "shortener".into());
    let port = std::env::var("PORT")
        .unwrap_or_else(|_| "8080".into())
        .parse()?;
    let base_url = std::env::var("BASE_URL").unwrap_or_else(|_| format!("http://localhost:{port}"));

    let mongo = Mongo::connect(url, &database)?
        .allow(shortener::COLLECTION, Access::ReadWrite)
        .allow(shortener::REMOVED, Access::ReadWrite);
    mongo.apply(shortener::MONGO_SCHEMA)?;

    let app = shortener::init(
        StdClock::new(),
        HermitRandom::new()?,
        mongo,
        shortener::Config {
            base_url,
            ttl: Duration::from_secs(7 * 24 * 3600),
        },
    );
    let listen = Listen {
        addr: ([0, 0, 0, 0], port).into(),
        threads: 4,
        queue: 64,
    };
    // Request stacks with a guard: a stack overflow ends only its request (ADR 0011).
    punk_server::install_request_stacks(listen.threads)?;
    // A graceful stop when the microVM runtime asks for one: new requests get 503, running
    // ones finish, then the guest exits 0 (ADR 0020).
    let app = punk_server::microvm::guest::Draining::new(app).stop_on_shutdown_line()?;
    ambit_server_hermit::serve(app, listen)?;
    Ok(())
}
