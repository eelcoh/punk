//! Wiring: which capabilities the punk app gets.
//!
//! The app connects with `DATABASE_URL` as a role that keeps to row-level security (no
//! superuser). Its tables and their policies are made at the start with `DATABASE_OWNER_URL`, a
//! role that owns them and lets the app's role use them; that is also when a new version of
//! `schema.sql` is applied (a migration). Without these settings it is the database `notes` on
//! this computer: you own the tables, and the app is the role `notes_app`. A database that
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

#[cfg(target_os = "hermit")]
use hermit::main;

#[cfg(not(target_os = "hermit"))]
use ambit_lockdown::{Grant, Lockdown};
#[cfg(not(target_os = "hermit"))]
use ambit_server_native::{Listen, OsRandom, StdClock};
#[cfg(not(target_os = "hermit"))]
use punk_server::Settings;
#[cfg(not(target_os = "hermit"))]
use punk_server_postgres::{Owner, Postgres};

/// The settings without `DATABASE_URL` and `DATABASE_OWNER_URL`: Postgres on this computer.
#[cfg(not(target_os = "hermit"))]
const APP_URL: &str = "postgres://notes_app@localhost/notes";
#[cfg(not(target_os = "hermit"))]
const OWNER_URL: &str = "postgres://localhost/notes";

#[cfg(not(target_os = "hermit"))]
fn main() -> std::process::ExitCode {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    ambit_server_native::init_tracing();
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("notes: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(not(target_os = "hermit"))]
fn run() -> Result<(), Box<dyn std::error::Error>> {
    let setting = |name: &str, default: &str| std::env::var(name).unwrap_or(default.to_owned());
    let url = setting("DATABASE_URL", APP_URL);
    let owner_url = setting("DATABASE_OWNER_URL", OWNER_URL);
    let ca = match std::env::var("DATABASE_CA") {
        Ok(value) => Some(value),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => return Err("DATABASE_CA: not valid UTF-8".into()),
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
    let database = Postgres::new_with_ca(&url, listen.threads, ca.as_deref())
        .map_err(|e| format!("DATABASE_URL: {e}"))?;
    let app_role = database
        .user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let server_addr = listen.addr;
    let startup = punk_server::health::Startup::new(notes::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = database.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("notes")
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve(pending, listen).map_err(|e| e.to_string())
        })?;
    let owner = Owner::connect_with_ca(&owner_url, ca.as_deref())
        .map_err(|e| format!("DATABASE_OWNER_URL (the role that owns the tables): {e}"))?;
    let applied = owner.migrate(notes::SCHEMA)?;
    for version in applied {
        tracing::info!("applied version {version} of schema.sql");
    }
    owner.grant_from_capabilities(&app_role, notes::CAPABILITIES)?;
    drop(owner);

    Lockdown::new()
        .allow(&database)
        .allow(&Grant::Listen(server_port))
        .apply_or_warn("notes")?;

    tracing::info!("notes listens on http://{}", server_addr);
    let settings = Settings::from_env(notes::SETTINGS);
    let app = notes::init(StdClock::new(), OsRandom, database, settings)?;
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
