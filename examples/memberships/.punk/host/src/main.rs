//! Wiring: which capabilities the punk app gets.
//!
//! The app connects with `DATABASE_URL` as a role that keeps to row-level security (no
//! superuser). Its tables and their policies are made at the start with `DATABASE_OWNER_URL`, a
//! role that owns them and lets the app's role use them; that is also when a new version of
//! `schema.sql` is applied (a migration). Without these settings it is the database `memberships` on
//! this computer: you own the tables, and the app is the role `memberships_app`. A database that
//! isn't on this computer gets TLS (`sslmode` and `sslrootcert` in the URLs say otherwise). The
//! server listens on `HOST` (default 127.0.0.1, this computer only; the container's is 0.0.0.0)
//! and `PORT` (8080). On Linux the server is then locked to its port and the database's port.
//!
//! The app's own settings are the environment variables that `SETTINGS` in `lib.rs` names, and
//! no others; the server doesn't start when they don't fit the app's `settings` decoder.
//!
//! As a Hermit unikernel the wiring is `hermit.rs` instead.

#[cfg(target_os = "hermit")]
mod hermit;

mod telemetry;

#[cfg(target_os = "hermit")]
use hermit::main;

#[cfg(not(target_os = "hermit"))]
use ambit_lockdown::{Grant, Lockdown};
#[cfg(not(target_os = "hermit"))]
use ambit_server_native::{DEFAULT_SHUTDOWN_DEADLINE, Listen, OsRandom, Shutdown, StdClock};
#[cfg(not(target_os = "hermit"))]
use punk_server::Settings;
#[cfg(not(target_os = "hermit"))]
use punk_server_postgres::{ClientIdentity, Owner, Postgres};

/// The settings without `DATABASE_URL` and `DATABASE_OWNER_URL`: Postgres on this computer.
#[cfg(not(target_os = "hermit"))]
const APP_URL: &str = "postgres://memberships_app@localhost/memberships";
#[cfg(not(target_os = "hermit"))]
const OWNER_URL: &str = "postgres://localhost/memberships";

#[cfg(not(target_os = "hermit"))]
fn main() -> std::process::ExitCode {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    #[cfg(not(feature = "otel"))]
    if let Err(error) = crate::telemetry::init_logging() {
        eprintln!("memberships: {error}");
        return std::process::ExitCode::FAILURE;
    }
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("memberships: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(not(target_os = "hermit"))]
fn run() -> Result<(), Box<dyn std::error::Error>> {
    // Block SIGTERM before any client, runtime, or worker thread is spawned so sigwait catches it.
    let shutdown = Shutdown::new();
    let sigterm_shutdown = shutdown.clone();
    punk_server::shutdown::on_sigterm(move || sigterm_shutdown.trigger())?;
    crate::telemetry::validate_app_settings(memberships::SETTINGS)?;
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
    let url = setting("DATABASE_URL", APP_URL);
    let owner_url = setting("DATABASE_OWNER_URL", OWNER_URL);
    fn optional_setting(name: &str) -> Result<Option<String>, String> {
        match std::env::var(name) {
            Ok(value) => Ok(Some(value)),
            Err(std::env::VarError::NotPresent) => Ok(None),
            Err(std::env::VarError::NotUnicode(_)) => Err(format!("{name}: not valid UTF-8")),
        }
    }
    let ca = optional_setting("DATABASE_CA")?;
    let certificate = optional_setting("DATABASE_CLIENT_CERT")?;
    let private_key = optional_setting("DATABASE_CLIENT_KEY")?;
    let identity = ClientIdentity {
        certificate: certificate.as_deref(),
        private_key: private_key.as_deref(),
    };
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
    let database =
        Postgres::new_with_client_identity(&url, listen.threads, ca.as_deref(), identity)
            .map_err(|e| format!("DATABASE_URL: {e}"))?;
    let app_role = database
        .user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let server_addr = listen.addr;
    let startup = punk_server::health::Startup::new(memberships::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = database.clone();
    #[cfg(feature = "otel")]
    let server_telemetry = telemetry_owner.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("memberships")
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
    let owner = Owner::connect_with_client_identity(&owner_url, ca.as_deref(), identity)
        .map_err(|e| format!("DATABASE_OWNER_URL (the role that owns the tables): {e}"))?;
    let applied = owner.migrate(memberships::SCHEMA)?;
    for version in applied {
        tracing::info!("applied version {version} of schema.sql");
    }
    owner.grant_from_capabilities(&app_role, memberships::CAPABILITIES)?;
    drop(owner);

    let lockdown = Lockdown::new()
        .allow(&database)
        .allow(&Grant::Listen(server_port));
    #[cfg(feature = "otel")]
    let lockdown = match collector_port {
        Some(port) => lockdown.allow(&Grant::Connect(port)),
        None => lockdown,
    };
    crate::telemetry::apply_lockdown(lockdown)?;

    tracing::info!("memberships listens on http://{}", server_addr);
    let settings = Settings::from_process(memberships::SETTINGS)?;
    let app = memberships::init(StdClock::new(), OsRandom, database, settings)?;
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
