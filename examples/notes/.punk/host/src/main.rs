//! Wiring: which capabilities the punk app gets.
//!
//! The app connects with `DATABASE_URL` (`postgres://notes_app:password@localhost/notes`), as a
//! role that keeps to row-level security (no superuser). The table and its policies are made at
//! the start with `DATABASE_OWNER_URL`, a role that owns them and lets the app's role use them.
//! On Linux the server is then locked to its port and the database's port.

use ambit_lockdown::{Grant, Lockdown};
use ambit_server_native::{Listen, OsRandom, StdClock};
use punk_server::Settings;
use punk_server_postgres::{Config, Owner, Postgres};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    ambit_server_native::init_tracing();

    let url =
        std::env::var("DATABASE_URL").map_err(|_| "set DATABASE_URL to the Postgres database")?;
    let owner_url = std::env::var("DATABASE_OWNER_URL")
        .map_err(|_| "set DATABASE_OWNER_URL to the role that owns the app's tables")?;
    let app_role = url
        .parse::<Config>()?
        .get_user()
        .ok_or("DATABASE_URL names no user")?
        .to_owned();

    let listen = Listen {
        addr: ([127, 0, 0, 1], 8080).into(),
        threads: 8,
        queue: 256,
    };
    let database = Postgres::new(&url, listen.threads)?;

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let startup = punk_server::health::Startup::new(notes::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = database.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("punk-notes")
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve(pending, listen).map_err(|e| e.to_string())
        })?;
    let owner = Owner::connect(&owner_url)?;
    owner.migrate(notes::SCHEMA)?;
    owner.grant_from_capabilities(&app_role, notes::CAPABILITIES)?;
    drop(owner);

    Lockdown::new()
        .allow(&database)
        .allow(&Grant::Listen(server_port))
        .apply_or_warn("punk-notes")?;

    let settings = Settings::from_env(notes::SETTINGS);
    let app = notes::init(StdClock::new(), OsRandom, database, settings)?;
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
