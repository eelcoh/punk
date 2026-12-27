//! @App@, with its source and generated schema under `src/` at the project root.

use ambit_caps::{Clock, Random};
use ambit_server::Handler;
use punk_server::{BadSettings, Database, Settings};

mod no_kv;
use no_kv::NoKv;

/// The tables the app needs; the wiring applies them as the tables' owner.
pub const SCHEMA: &str = include_str!(concat!(env!("OUT_DIR"), "/schema.sql"));

/// The names of the settings the app reads (its `settings` decoder in `src/Main.punk`). The wiring
/// takes these from the environment, and no others.
pub const SETTINGS: &[&str] = &[];

/// The app's capabilities.json, which `build.rs` copies: the server applies its limits.
pub const CAPABILITIES: &str = include_str!(concat!(env!("OUT_DIR"), "/capabilities.json"));

/// The app's capabilities: a clock, randomness, a database, and its settings.
pub fn init(
    clock: impl Clock,
    random: impl Random,
    database: impl Database,
    settings: Settings,
) -> Result<impl Handler, BadSettings> {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    Ok(punk_server::App::new(clock, random, NoKv, settings)?
        .with_database(database)?
        .with_capabilities_json(CAPABILITIES)?)
}

// Strong references to every runtime and hosted symbol declared by `platforms/server/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
