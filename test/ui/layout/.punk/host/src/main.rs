//! The wiring: the fixture gets the system clock, on ambit's native terminal.
fn main() -> std::io::Result<()> {
    let app =
        punk_ui_layout_fixture::init(ambit_caps_native::StdClock::new()).with_colors(colors());
    ambit_tui_native::run(app, Default::default())?;
    Ok(())
}

/// The colours of this terminal: none (`NO_COLOR`), truecolor, 256 or 16 (`COLORTERM` and `TERM`).
fn colors() -> punk_tui::Colors {
    let no_color = std::env::var("NO_COLOR").ok();
    let colorterm = std::env::var("COLORTERM").ok();
    let term = std::env::var("TERM").ok();
    punk_tui::Colors::detect_env(no_color.as_deref(), colorterm.as_deref(), term.as_deref())
}
