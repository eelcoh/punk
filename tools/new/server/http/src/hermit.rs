use std::process::ExitCode;

use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use hermit as _;
use punk_server::hermit_secrets::HermitSecrets;

pub fn main() -> ExitCode {
    #[cfg(not(feature = "otel"))]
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
    crate::telemetry::validate_app_settings(@crate@::SETTINGS)?;
    #[cfg(feature = "otel")]
    let telemetry_owner = punk_server::telemetry::Owner::default();
    let port: u16 = std::env::var("PORT")
        .unwrap_or_else(|_| "8080".into())
        .parse()
        .map_err(|error| format!("PORT: {error}"))?;
    let listen = Listen {
        addr: ([0, 0, 0, 0], port).into(),
        threads: 4,
        queue: 64,
    };
    // Serve probes before fetching secrets and applying migrations.
    let server_addr = listen.addr;
    let startup = punk_server::health::Startup::new(@crate@::CAPABILITIES)?;
    let pending = startup.clone();
    #[cfg(feature = "otel")]
    let server_telemetry = telemetry_owner.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            punk_server::install_request_stacks(listen.threads)?;
            let draining = punk_server::microvm::guest::Draining::new(pending);
            #[cfg(feature = "otel")]
            let pending = draining.stop_on_shutdown_line_then(move || {
                server_telemetry.shutdown();
            });
            #[cfg(not(feature = "otel"))]
            let pending = draining.stop_on_shutdown_line();
            let pending = pending.map_err(|e| e.to_string())?;
            ambit_server_hermit::serve(pending, listen).map_err(|e| e.to_string())
        })?;

    let secrets = HermitSecrets::load(false, @crate@::SETTINGS)?;
    #[cfg(feature = "otel")]
    let installed = crate::telemetry::hermit(&secrets)?.install_subscriber(false)?;

    tracing::info!("@app@ listens on http://{}", server_addr);
    let settings = secrets.settings(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), HermitRandom::new()?, settings)?;
    #[cfg(feature = "otel")]
    let Some(app) = crate::telemetry::activate(&telemetry_owner, installed, app)? else {
        return Ok(());
    };
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
