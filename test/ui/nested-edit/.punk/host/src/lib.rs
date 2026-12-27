//! Regression fixture for #338 (`../../src/Main.punk`): a 9-field record updated inside nested
//! tag unions, as an ambit tui app.

use ambit_caps::Clock;

/// The app; it reads no files.
pub fn init(clock: impl Clock) -> punk_tui::App {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    punk_tui::App::new(punk_tui::NoFolder, clock)
}

include!(concat!(env!("OUT_DIR"), "/commands.rs"));

// Strong references to every runtime and hosted symbol declared by `platforms/tui/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
