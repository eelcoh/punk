//! The wiring: the app gets the system clock and zone, on ambit's native terminal.
fn main() -> std::io::Result<()> {
    let app = @crate@::init(ambit_caps_native::StdClock::new())
        .with_colors(colors())
        .with_zone(&zone());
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

/// The zone of this machine, for `Time.here`: the one `TZ` names, else `/etc/localtime`; UTC
/// when neither reads as one. A name such as `Europe/Amsterdam` is read under
/// `/usr/share/zoneinfo`; an absolute path (`TZ=:/etc/zone`) is read as it is, as glibc does.
/// The variable is the user's own, and its bytes only ever become a zone.
fn zone() -> punk_tui::Zone {
    let path = match std::env::var("TZ") {
        Ok(name) if !name.is_empty() => {
            let name = name.trim_start_matches(':');
            if name.split('/').any(|part| part == "..") {
                return punk_tui::Zone::utc();
            }
            std::path::Path::new("/usr/share/zoneinfo").join(name)
        }
        _ => std::path::PathBuf::from("/etc/localtime"),
    };
    std::fs::read(path)
        .ok()
        .and_then(|bytes| punk_tui::Zone::from_tzif(&bytes))
        .unwrap_or_else(punk_tui::Zone::utc)
}
