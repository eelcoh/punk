//! Compiled punk TUI (`../../src/Main.punk`) exposed as a Rust library for embedding.

use ambit_caps::Clock;

/// Creates the app. It reads no files directly: the embedding Rust program implements
/// [`Commands`] to read and save settings and inspect the workspace.
pub fn init(clock: impl Clock) -> punk_tui::App {
    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);
    punk_tui::App::new(punk_tui::NoFolder, clock)
}

// The typed `Commands` trait and `WithCommands` extension generated from `punk.toml` (ADR 0028).
include!(concat!(env!("OUT_DIR"), "/commands.rs"));

// Strong references to every runtime and hosted symbol declared by `platforms/tui/main.roc` (#504).
include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));
