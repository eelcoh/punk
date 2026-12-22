//! Embedding binary: owns `main`, parses CLI flags, manages settings, and runs the compiled
//! `embed-ui` punk TUI in a restart loop on ambit's native terminal.

use std::process::ExitCode;

fn main() -> ExitCode {
    let cli = match embed_demo::parse_args(std::env::args_os().skip(1)) {
        Ok(cli) => cli,
        Err(err) => {
            eprintln!("embed-demo: {err}");
            eprintln!("usage: embed-demo [--settings PATH] [--workspace PATH] [--greeting TEXT]");
            return ExitCode::from(2);
        }
    };
    if cli.help {
        println!("usage: embed-demo [--settings PATH] [--workspace PATH] [--greeting TEXT]");
        return ExitCode::SUCCESS;
    }

    let no_color = std::env::var("NO_COLOR").ok();
    let colorterm = std::env::var("COLORTERM").ok();
    let term = std::env::var("TERM").ok();
    let colors =
        punk_tui::Colors::detect_env(no_color.as_deref(), colorterm.as_deref(), term.as_deref());

    match embed_demo::run_session(&cli, ambit_caps_native::StdClock::new, colors, |app| {
        ambit_tui_native::run(app, Default::default()).map(|_| ())
    }) {
        Ok(_) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("embed-demo: {err}");
            ExitCode::FAILURE
        }
    }
}
