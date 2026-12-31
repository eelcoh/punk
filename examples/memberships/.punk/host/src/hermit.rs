//! Wiring as a Hermit unikernel: the same app and database as `main.rs`, on ambit's hermit
//! backend.
//!
//! The image is the whole machine: no other files or programs exist in it, so there is nothing
//! to lock down. Non-secret config (`PORT`, optional `DATABASE_CA`, and `PUNK_SECRETS_URL`) comes
//! from the kernel command line (`env=NAME=value`, QEMU's `-append`); secrets (`DATABASE_URL`,
//! `DATABASE_OWNER_URL`, the optional client certificate `DATABASE_CLIENT_CERT` and
//! `DATABASE_CLIENT_KEY`, and the app's `SETTINGS` in `lib.rs`) are fetched once at startup from
//! `PUNK_SECRETS_URL` (`libexec/punk-secrets` in `unikernel.sh`). QEMU's own network reaches the
//! computer it runs on at 10.0.2.2. The server listens on port `PORT` (8080) of every address of
//! the VM.

use std::process::ExitCode;

// The kernel, with the features Cargo.toml gives it.
use hermit as _;

use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use punk_server::hermit_secrets::HermitSecrets;
use punk_server_postgres::{ClientIdentity, Owner, Postgres};

/// Optional custom CA PEM bundle embedded at build time from `DATABASE_CA` or `ca.pem`.
const EMBEDDED_CA: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/database-ca.pem"));

pub fn main() -> ExitCode {
    #[cfg(not(feature = "otel"))]
    ambit_server_hermit::init_tracing();
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("memberships: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    crate::telemetry::validate_app_settings(memberships::SETTINGS)?;
    #[cfg(feature = "otel")]
    let telemetry_owner = punk_server::telemetry::Owner::default();
    let port: u16 = std::env::var("PORT")
        .unwrap_or("8080".to_owned())
        .parse()
        .map_err(|e| format!("PORT: {e}"))?;

    let listen = Listen {
        addr: ([0, 0, 0, 0], port).into(),
        threads: 4,
        queue: 64,
    };
    // Serve probes before fetching secrets and applying migrations.
    let server_addr = listen.addr;
    let server_threads = listen.threads;
    let startup = punk_server::health::Startup::new(memberships::CAPABILITIES)?;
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

    let secrets = HermitSecrets::load(true, memberships::SETTINGS)?;
    #[cfg(feature = "otel")]
    let installed = crate::telemetry::hermit(&secrets)?.install_subscriber(false)?;

    // The client certificate comes with its key through the secret bundle, never on the
    // kernel command line, whose 4 KiB a certificate chain would fill (#195).
    if std::env::var_os("DATABASE_CLIENT_CERT").is_some() {
        return Err("DATABASE_CLIENT_CERT must not be passed on Hermit's kernel command line (-append); pass it through PUNK_SECRETS_URL (or run unikernel.sh)".into());
    }
    let identity = ClientIdentity {
        certificate: secrets.get("DATABASE_CLIENT_CERT"),
        private_key: secrets.get("DATABASE_CLIENT_KEY"),
    };
    let url = secrets.require("DATABASE_URL")?;
    let owner_url = secrets.require("DATABASE_OWNER_URL")?;
    let runtime_ca = match std::env::var("DATABASE_CA") {
        Ok(value) => Some(value),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => return Err("DATABASE_CA: not valid UTF-8".into()),
    };
    if !EMBEDDED_CA.is_empty() && runtime_ca.is_some() {
        return Err(
            "DATABASE_CA is both embedded at build time and set at runtime: use one or the other"
                .into(),
        );
    }

    let database = if !EMBEDDED_CA.is_empty() {
        Postgres::new_with_ca_pem_and_identity(url, server_threads, Some(EMBEDDED_CA), identity)
    } else {
        Postgres::new_with_client_identity(url, server_threads, runtime_ca.as_deref(), identity)
    }
    .map_err(|e| format!("DATABASE_URL: {e}"))?;
    let app_role = database
        .user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    let owner = if !EMBEDDED_CA.is_empty() {
        Owner::connect_with_ca_pem_and_identity(owner_url, Some(EMBEDDED_CA), identity)
    } else {
        Owner::connect_with_client_identity(owner_url, runtime_ca.as_deref(), identity)
    }
    .map_err(|e| format!("DATABASE_OWNER_URL (the role that owns the tables): {e}"))?;
    let applied = owner.migrate(memberships::SCHEMA)?;
    for version in applied {
        tracing::info!("applied version {version} of schema.sql");
    }
    // Logged on both sides, so a startup that stops here says where (#411).
    tracing::info!("granting table privileges to {app_role}");
    owner.grant_from_capabilities(&app_role, memberships::CAPABILITIES)?;
    // Waits a few seconds at most for the server to close the connection (#411).
    drop(owner);

    tracing::info!("memberships listens on http://{}", server_addr);
    let settings = secrets.settings(memberships::SETTINGS)?;
    let app = memberships::init(StdClock::new(), HermitRandom::new()?, database, settings)?;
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
