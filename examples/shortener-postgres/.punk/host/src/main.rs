//! Wiring: which capabilities the punk app gets, and with what configuration.
//!
//! The database comes from `DATABASE_URL` (`postgres://app:password@localhost/links`); the
//! app never sees it. Its role keeps to row-level security (no superuser): the tables and their
//! policies are made at the start by `DATABASE_OWNER_URL`, a role that owns them, which lets the
//! app's role use them. On Linux the server is locked to its port and the database's port: no
//! files, no other connections, no other programs.

use std::time::Duration;

use ambit_lockdown::{Grant, Lockdown};
use ambit_server_native::{Listen, OsRandom, StdClock};
use punk_server_postgres::{Config, Owner, Postgres};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    ambit_server_native::init_tracing();

    let url =
        std::env::var("DATABASE_URL").map_err(|_| "set DATABASE_URL to the Postgres database")?;
    let listen = Listen {
        addr: ([127, 0, 0, 1], 8080).into(),
        threads: 8,
        queue: 256,
    };
    let owner_url = std::env::var("DATABASE_OWNER_URL")
        .map_err(|_| "set DATABASE_OWNER_URL to the role that owns the app's tables")?;
    let app_role = url
        .parse::<Config>()?
        .get_user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    // One connection per server thread: no request waits for a connection.
    let database = Postgres::new(&url, listen.threads)?;

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let startup = punk_server::health::Startup::new(shortener::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = database.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("punk-shortener-postgres")
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve(pending, listen).map_err(|e| e.to_string())
        })?;
    let owner = Owner::connect(&owner_url)?;
    owner.migrate(shortener::SCHEMA)?;
    owner.grant_from_capabilities(&app_role, shortener::CAPABILITIES)?;
    drop(owner);

    Lockdown::new()
        .allow(&database)
        .allow(&Grant::Listen(server_port))
        .apply_or_warn("punk-shortener-postgres")?;

    let config = shortener::Config {
        base_url: "http://localhost:8080".into(),
        ttl: Duration::from_secs(7 * 24 * 3600),
    };
    let app = shortener::init(StdClock::new(), OsRandom, database, config);
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
