//! The commands fixture of the Element conformance suite (`../../src/Main.punk`, ADR 0027), as an
//! ambit tui app.

use ambit_caps::Clock;

/// The app; it reads no files.
pub fn init(clock: impl Clock) -> punk_tui::App {
    punk_tui::App::new(punk_tui::NoFolder, clock)
}
