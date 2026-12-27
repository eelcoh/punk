//! Wires the capabilities and settings of the app in `src/Main.punk`.

use ambit_caps::{Clock, Random};
use ambit_server::Handler;
use punk_server::{BadSettings, Settings};

mod no_kv;
use no_kv::NoKv;

/// Environment variables the app's settings decoder can read.
pub const SETTINGS: &[&str] = &[];

/// The app's generated capability report and request limits.
pub const CAPABILITIES: &str = include_str!(concat!(env!("OUT_DIR"), "/capabilities.json"));

pub fn init(
    clock: impl Clock,
    random: impl Random,
    settings: Settings,
) -> Result<impl Handler, BadSettings> {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    punk_server::App::new(clock, random, NoKv, settings)?.with_capabilities_json(CAPABILITIES)
}

// Strong references to every runtime and hosted symbol declared by `platforms/server/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
