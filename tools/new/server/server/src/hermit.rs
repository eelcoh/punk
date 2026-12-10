//! Wiring as a Hermit unikernel: the same app and database as `main.rs`, on ambit's hermit
//! backend.
//!
//! The image is the whole machine: no other files or programs exist in it, so there is nothing
//! to lock down. The settings come from the kernel's command line (`env=NAME=value`, QEMU's
//! `-append`): `DATABASE_URL` and `DATABASE_OWNER_URL` as in `main.rs`, but without defaults,
//! because the unikernel has no Postgres of its own and no user name to take. QEMU's own
//! network reaches the computer it runs on at 10.0.2.2. The server listens on port `PORT`
//! (8080) of every address of the VM.
//!
//! The app's own settings (`SETTINGS` in `lib.rs`) come from the command line too.

use std::process::ExitCode;

// The kernel, with the features Cargo.toml gives it.
use hermit as _;

use ambit_server_hermit::{HermitRandom, Listen, StdClock};
use punk_server::Settings;
use punk_server_postgres::{Owner, Postgres};

/// Optional custom CA PEM bundle embedded at build time from `DATABASE_CA` or `ca.pem`.
const EMBEDDED_CA: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/database-ca.pem"));

pub fn main() -> ExitCode {
    ambit_server_hermit::init_tracing();
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("@app@: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let needed = |name: &str| {
        std::env::var(name).map_err(|_| format!("{name} is not set: give it as env={name}=..."))
    };
    let url = needed("DATABASE_URL")?;
    let owner_url = needed("DATABASE_OWNER_URL")?;
    if std::env::var_os("DATABASE_CLIENT_KEY").is_some()
        || std::env::var_os("DATABASE_CLIENT_CERT").is_some()
    {
        return Err("client certificates on Hermit wait for the secret channel (see #194)".into());
    }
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
    let port: u16 = std::env::var("PORT")
        .unwrap_or("8080".to_owned())
        .parse()
        .map_err(|e| format!("PORT: {e}"))?;

    let listen = Listen {
        addr: ([0, 0, 0, 0], port).into(),
        threads: 4,
        queue: 64,
    };
    let database = if !EMBEDDED_CA.is_empty() {
        Postgres::new_with_ca_pem(&url, listen.threads, Some(EMBEDDED_CA))
    } else {
        Postgres::new_with_ca(&url, listen.threads, runtime_ca.as_deref())
    }
    .map_err(|e| format!("DATABASE_URL: {e}"))?;
    let app_role = database
        .user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    let owner = if !EMBEDDED_CA.is_empty() {
        Owner::connect_with_ca_pem(&owner_url, Some(EMBEDDED_CA))
    } else {
        Owner::connect_with_ca(&owner_url, runtime_ca.as_deref())
    }
    .map_err(|e| format!("DATABASE_OWNER_URL (the role that owns the tables): {e}"))?;
    let applied = owner.migrate(@crate@::SCHEMA)?;
    for version in applied {
        tracing::info!("applied version {version} of schema.sql");
    }
    owner.grant_from_capabilities(&app_role, @crate@::CAPABILITIES)?;
    drop(owner);

    tracing::info!("@app@ listens on http://{}", listen.addr);
    let settings = Settings::from_process(@crate@::SETTINGS)?;
    let app = @crate@::init(StdClock::new(), HermitRandom::new()?, database, settings)?;
    ambit_server_hermit::serve(app, listen)?;
    Ok(())
}
