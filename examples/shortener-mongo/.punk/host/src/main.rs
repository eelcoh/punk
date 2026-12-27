//! Wiring: which capabilities the punk app gets, and with what configuration.
//!
//! The database comes from `MONGO_URL` (`mongodb://app:password@localhost:27017`) and
//! `MONGO_DATABASE` (default `shortener`); the app never sees them, and may only read and write
//! the collections `links` and `removed`. On Linux the server is locked to its port and the database's port:
//! no files, no other connections, no other programs.

#[cfg(target_os = "hermit")]
mod hermit;

#[cfg(target_os = "hermit")]
use hermit::main;

#[cfg(not(target_os = "hermit"))]
use std::time::Duration;

#[cfg(not(target_os = "hermit"))]
use ambit_lockdown::{Grant, Lockdown};
#[cfg(not(target_os = "hermit"))]
use ambit_server_native::{Listen, OsRandom, StdClock};
#[cfg(not(target_os = "hermit"))]
use punk_server_mongo::{Access, Mongo};

#[cfg(not(target_os = "hermit"))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    // containerd's shim may run this binary as its microVM runtime (ADR 0020).
    punk_server::microvm::exit_if_runtime_call();
    ambit_server_native::init_tracing();

    let url = std::env::var("MONGO_URL").map_err(|_| "set MONGO_URL to the Mongo server")?;
    let name = std::env::var("MONGO_DATABASE").unwrap_or_else(|_| "shortener".into());
    let listen = Listen {
        addr: ([127, 0, 0, 1], 8080).into(),
        threads: 8,
        queue: 256,
    };
    let mongo = Mongo::connect(&url, &name)?
        .allow(shortener::COLLECTION, Access::ReadWrite)
        .allow(shortener::REMOVED, Access::ReadWrite);
    // The indexes of the program's mongo.json, before the first request.

    // The listener has its own lockdown before it starts workers. Startup work
    // and its original main-thread lockdown keep their existing order.
    let server_port = listen.addr.port();
    let startup = punk_server::health::Startup::new(shortener::CAPABILITIES)?;
    let pending = startup.clone();
    let server_database = mongo.clone();
    let server = std::thread::Builder::new()
        .name("http-startup".into())
        .spawn(move || -> Result<(), String> {
            Lockdown::new()
                .allow(&server_database)
                .allow(&Grant::Listen(server_port))
                .apply_or_warn("punk-shortener-mongo")
                .map_err(|e| e.to_string())?;
            punk_server::install_request_stacks(listen.threads)?;
            ambit_server_native::serve(pending, listen).map_err(|e| e.to_string())
        })?;
    mongo.apply(shortener::MONGO_SCHEMA)?;

    Lockdown::new()
        .allow(&mongo)
        .allow(&Grant::Listen(server_port))
        .apply_or_warn("punk-shortener-mongo")?;

    let config = shortener::Config {
        base_url: "http://localhost:8080".into(),
        ttl: Duration::from_secs(7 * 24 * 3600),
    };
    let app = shortener::init(StdClock::new(), OsRandom, mongo, config);
    startup.publish(app)?;
    server
        .join()
        .map_err(|_| "HTTP listener thread panicked")??;
    Ok(())
}
