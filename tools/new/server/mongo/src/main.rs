//! Wiring: which capabilities the punk app gets.
//!
//! The app connects with `MONGO_URL` (default `mongodb://localhost:27017`) and `MONGO_DATABASE`
//! (default `@app@`); it may only use the collections declared in `punk.toml` (`capabilities.json`).
//! A database that isn't on this computer gets TLS (`tls=false` or `tlsCAFile=...` in the URL say
//! otherwise). The server listens on `HOST` (default 127.0.0.1, this computer only; the
//! container's is 0.0.0.0) and `PORT` (8080). On Linux the server is then locked to its port and
//! the database's port.
//!
//! The app's own settings are the environment variables that `SETTINGS` in `lib.rs` names, and
//! no others; the server doesn't start when they don't fit the app's `settings` decoder.

mod telemetry;

use ambit_lockdown::{Grant, Lockdown};
use ambit_server_native::{DEFAULT_SHUTDOWN_DEADLINE, Listen, OsRandom, Shutdown, StdClock};
use punk_server::Settings;
use punk_server_mongo::Mongo;

/// The settings without `MONGO_URL` and `MONGO_DATABASE`: MongoDB on this computer.
const DEFAULT_URL: &str = "mongodb://localhost:27017";
const DEFAULT_DATABASE: &str = "@app@";

fn main() -> std::process::ExitCode {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    #[cfg(not(feature = "otel"))]
    if let Err(error) = crate::telemetry::init_logging() {
        eprintln!("@app@: {error}");
        return std::process::ExitCode::FAILURE;
    }
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("@app@: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    // Block SIGTERM before Mongo::connect starts tokio runtime threads so sigwait catches it.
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

    let setting = |name: &str, default: &str| std::env::var(name).unwrap_or(default.to_owned());
    let url = setting("MONGO_URL", DEFAULT_URL);
    let database = setting("MONGO_DATABASE", DEFAULT_DATABASE);
    let host: std::net::IpAddr = setting("HOST", "127.0.0.1")
        .parse()
        .map_err(|e| format!("HOST: {e}"))?;
    let port: u16 = setting("PORT", "8080")
        .parse()
        .map_err(|e| format!("PORT: {e}"))?;

    let listen = Listen {
        addr: (host, port).into(),
        threads: 8,
        queue: 256,
    };
    let mongo = Mongo::connect(&url, &database)
        .map_err(|e| format!("MONGO_URL: {e}"))?
        .allow_from_capabilities(@crate@::CAPABILITIES)?;

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let server_addr = listen.addr;
    let startup = punk_server::health::Startup::new(@crate@::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = mongo.clone();
    #[cfg(feature = "otel")]
    let server_telemetry = telemetry_owner.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("@app@")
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
    mongo.apply(@crate@::MONGO_SCHEMA)?;

    let lockdown = Lockdown::new()
        .allow(&mongo)
        .allow(&Grant::Listen(server_port));
    #[cfg(feature = "otel")]
    let lockdown = match collector_port {
        Some(port) => lockdown.allow(&Grant::Connect(port)),
        None => lockdown,
    };
    crate::telemetry::apply_lockdown(lockdown)?;

    tracing::info!("@app@ listens on http://{}", server_addr);
    let settings = Settings::from_process(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), OsRandom, mongo, settings)?;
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
