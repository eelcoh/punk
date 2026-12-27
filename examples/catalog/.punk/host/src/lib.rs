//! The catalog, compiled from `../../src/Main.punk` (see build.rs), as an ambit tui app.

use ambit_caps::Clock;

/// The app. It reads no files itself: the program that runs it lists and copies them, as host
/// commands (`Commands`, below). The platform takes a clock.
pub fn init(clock: impl Clock) -> punk_tui::App {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    punk_tui::App::new(punk_tui::NoFolder, clock)
}

// The host commands of punk.toml's [tui.commands] (ADR 0028): the `Commands` trait, one method
// per command, and `WithCommands`, which gives an implementation to the app. `punk build`
// writes it (see build.rs).
include!(concat!(env!("OUT_DIR"), "/commands.rs"));

// Strong references to every runtime and hosted symbol declared by `platforms/tui/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
