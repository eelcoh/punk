//! @App@, with its source and generated Mongo schema under `src/` at the project root.

use ambit_caps::{Clock, Random};
use ambit_server::Handler;
use punk_server::{BadSettings, Documents, Settings};

mod no_kv;
use no_kv::NoKv;

/// The collections, indexes, and validators the app declares (`src/mongo.json`, made by
/// `punk check --schema`): the wiring applies them when the server starts.
pub const MONGO_SCHEMA: &str = include_str!(concat!(env!("OUT_DIR"), "/mongo.json"));

/// The names of the settings the app reads (its `settings` decoder in `src/Main.punk`). The wiring
/// takes these from the environment, and no others.
pub const SETTINGS: &[&str] = &[];

/// The app's capabilities.json, which `build.rs` copies: the server applies its limits and
/// declared Mongo collections.
pub const CAPABILITIES: &str = include_str!(concat!(env!("OUT_DIR"), "/capabilities.json"));

/// The app's capabilities: a clock, randomness, MongoDB documents, and its settings.
pub fn init(
    clock: impl Clock,
    random: impl Random,
    documents: impl Documents,
    settings: Settings,
) -> Result<impl Handler, BadSettings> {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    Ok(punk_server::App::new(clock, random, NoKv, settings)?
        .with_documents(documents)
        .with_capabilities_json(CAPABILITIES)?)
}

// Strong references to every runtime and hosted symbol declared by `platforms/server/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
