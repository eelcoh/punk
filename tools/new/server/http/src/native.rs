use std::net::IpAddr;
use std::process::ExitCode;

use ambit_lockdown::{Grant, Lockdown};
use ambit_server_native::{DEFAULT_SHUTDOWN_DEADLINE, Listen, OsRandom, Shutdown, StdClock};
use punk_server::Settings;

pub fn main() -> ExitCode {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    ambit_server_native::init_tracing();
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("@app@: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    // Block SIGTERM before any thread is spawned so sigwait catches it.
    let shutdown = Shutdown::new();
    let sigterm_shutdown = shutdown.clone();
    punk_server::shutdown::on_sigterm(move || sigterm_shutdown.trigger())?;

    let host: IpAddr = std::env::var("HOST")
        .unwrap_or_else(|_| "127.0.0.1".into())
        .parse()
        .map_err(|error| format!("HOST: {error}"))?;
    let port: u16 = std::env::var("PORT")
        .unwrap_or_else(|_| "8080".into())
        .parse()
        .map_err(|error| format!("PORT: {error}"))?;
    let listen = Listen {
        addr: (host, port).into(),
        threads: 8,
        queue: 256,
    };

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_addr = listen.addr;
    let startup = punk_server::health::Startup::new(@crate@::CAPABILITIES)?;
    let pending = startup.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&Grant::Listen(port))
                .apply_or_warn("@app@")
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve_with_shutdown(
                pending,
                listen,
                shutdown,
                DEFAULT_SHUTDOWN_DEADLINE,
                || {},
            )
            .map_err(|e| e.to_string())
        })?;
    Lockdown::new()
        .allow(&Grant::Listen(port))
        .apply_or_warn("@app@")?;

    tracing::info!("@app@ listens on http://{}", server_addr);
    let settings = Settings::from_process(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), OsRandom, settings)?;
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
