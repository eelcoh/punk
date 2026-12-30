use std::net::IpAddr;
use std::process::ExitCode;

use ambit_lockdown::{Grant, Lockdown};
use ambit_server_native::{DEFAULT_SHUTDOWN_DEADLINE, Listen, OsRandom, Shutdown, StdClock};
use punk_server::Settings;

pub fn main() -> ExitCode {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    #[cfg(not(feature = "otel"))]
    if let Err(error) = crate::telemetry::init_logging() {
        eprintln!("@app@: {error}");
        return std::process::ExitCode::FAILURE;
    }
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
    crate::telemetry::validate_app_settings(@crate@::SETTINGS)?;
    #[cfg(feature = "otel")]
    let telemetry_owner = punk_server::telemetry::Owner::default();
    #[cfg(feature = "otel")]
    let prepared = crate::telemetry::native()?;
    #[cfg(feature = "otel")]
    let collector_port = prepared.inspect_transport(|transport| transport.port());
    #[cfg(feature = "otel")]
    let installed = prepared.install_subscriber_with_format(
        crate::telemetry::log_ansi(),
        crate::telemetry::log_format()?,
    )?;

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
    #[cfg(feature = "otel")]
    let server_telemetry = telemetry_owner.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            crate::telemetry::apply_lockdown(Lockdown::new().allow(&Grant::Listen(port)))
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve_with_shutdown(
                pending,
                listen,
                shutdown,
                DEFAULT_SHUTDOWN_DEADLINE,
                move || {
                    #[cfg(feature = "otel")]
                    server_telemetry.shutdown();
                },
            )
            .map_err(|e| e.to_string())
        })?;
    let lockdown = Lockdown::new().allow(&Grant::Listen(port));
    #[cfg(feature = "otel")]
    let lockdown = match collector_port {
        Some(port) => lockdown.allow(&Grant::Connect(port)),
        None => lockdown,
    };
    crate::telemetry::apply_lockdown(lockdown)?;

    tracing::info!("@app@ listens on http://{}", server_addr);
    let settings = Settings::from_process(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), OsRandom, settings)?;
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
