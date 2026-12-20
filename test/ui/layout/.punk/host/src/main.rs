//! The wiring: the fixture gets the system clock, on ambit's native terminal.
fn main() -> std::io::Result<()> {
    let app =
        punk_ui_layout_fixture::init(ambit_caps_native::StdClock::new()).with_colors(colors());
    ambit_tui_native::run(app, Default::default())?;
    Ok(())
}

/// The colours of this terminal: truecolor, 256 or 16 (from `COLORTERM` and `TERM`).
fn colors() -> punk_tui::Colors {
    let colorterm = std::env::var("COLORTERM").ok();
    let term = std::env::var("TERM").ok();
    punk_tui::Colors::detect(colorterm.as_deref(), term.as_deref())
}
