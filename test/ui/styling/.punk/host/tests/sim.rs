//! The styling fixture on ambit's sim (#366): what the terminal makes of elm-ui's look
//! attributes and `wrappedRow`.

use std::time::UNIX_EPOCH;

use ambit_tui::style::{Color, Modifier};
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_styling::init;

fn start() -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(init(clock.clone()), clock, 30, 24)
}

fn lines(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .collect()
}

/// The cell where `text` starts on the screen.
fn find(sim: &Sim<App>, text: &str) -> (u16, u16) {
    for (y, line) in lines(sim).iter().enumerate() {
        if let Some(at) = line.find(text) {
            let x = line[..at].chars().count();
            return (x as u16, y as u16);
        }
    }
    panic!("{text:?} is not on the screen:\n{}", sim.screen());
}

#[test]
fn draws_wrapped_rows_sides_and_dashes() {
    let sim = start();
    assert_eq!(
        lines(&sim)[..15].join("\n"),
        "alpha beta\n\ngamma delta\n\nepsilon\n\nrule\n────\n\n┌┄┄┄┄┐ ┌┈┈┈┐\n┆dash┆ ┊dot┊\n└┄┄┄┄┘ └┈┈┈┘\n\nmedium semi plain\n"
    );
}

#[test]
fn weights_from_semi_bold_up_are_bold_and_the_last_weight_wins() {
    let sim = start();
    let buf = sim.buffer();
    let bold = |text: &str| buf[find(&sim, text)].modifier.contains(Modifier::BOLD);
    assert!(!bold("medium"));
    assert!(bold("semi"));
    assert!(!bold("plain"));
}

#[test]
fn a_transparent_background_is_none_and_any_other_alpha_is_opaque() {
    let sim = start();
    let buf = sim.buffer();
    assert_eq!(buf[find(&sim, "clear")].bg, Color::Reset);
    assert_eq!(buf[find(&sim, "half")].bg, Color::Rgb(0, 0, 255));
}

#[test]
fn browser_only_attributes_change_nothing_in_the_terminal() {
    let sim = start();
    let (x, y) = find(&sim, "look");
    let cell = &sim.buffer()[(x, y)];
    assert_eq!(cell.bg, Color::Reset);
    assert!(cell.modifier.is_empty());
}

#[test]
fn focused_decorations_replace_the_reversed_focus() {
    // The button is the only element that takes focus.
    let mut sim = start();
    sim.key(ambit_tui::KeyCode::Tab);
    let at = find(&sim, "go");
    let cell = &sim.buffer()[at];
    assert_eq!(cell.bg, Color::Rgb(0, 128, 0), "{}", sim.screen());
    assert!(cell.modifier.contains(Modifier::BOLD));
    assert!(!cell.modifier.contains(Modifier::REVERSED));
    // `Element.width` is not a decoration: the button keeps its size.
    assert_eq!(lines(&sim)[at.1 as usize].trim(), "go");
}
