//! The counter, compiled from `../Counter.punk` (see build.rs), as an ambit tui app.

use ambit_caps::Clock;

/// The app with its one capability, the clock its timer counts with. It reads no files.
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
