//! Buttons that are on or off, the current step and headings on ambit's sim (ADR 0027, amendment
//! "accessible choices"): markers that need no colour, in front of labels that stay in place.

use std::time::UNIX_EPOCH;

use ambit_tui::KeyCode;
use ambit_tui::style::Modifier;
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::{App, Colors};
use punk_ui_region::init;

fn sized(width: u16) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    let app = init(clock.clone()).with_colors(Colors::NoColor);
    Sim::new(app, clock, width, 14)
}

fn start() -> Sim<App> {
    sized(40)
}

fn lines(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .collect()
}

fn line(sim: &Sim<App>, n: usize) -> String {
    lines(sim)[n].clone()
}

/// The text of the cells with this modifier, by line.
fn with(sim: &Sim<App>, modifier: Modifier) -> Vec<String> {
    let buf = sim.buffer();
    let area = buf.area;
    let mut out = Vec::new();
    for y in area.y..area.y + area.height {
        let text: String = (area.x..area.x + area.width)
            .map(|x| &buf[(x, y)])
            .filter(|c| c.modifier.contains(modifier))
            .map(|c| c.symbol())
            .collect();
        if !text.trim().is_empty() {
            out.push(text.trim_end().to_string());
        }
    }
    out
}

#[test]
fn shows_states_and_the_current_step_without_colour() {
    let sim = start();
    assert_eq!(
        lines(&sim),
        [
            "> Cart  Address  支付",
            "Your order",
            // Of two states the last counts; a button that does nothing shows its state too.
            "[off] Bold  ┌────────────┐  ✕",
            "            │[on]  Locked│",
            "            └────────────┘",
            "Notes for us",
            "Help",
            "Foot",
            // Where they say nothing about the element, nothing is drawn.
            "Name",
            "Size ( ) One",
            "Plain",
            "Light",
            // In a paragraph the marker is part of the text.
            "Go to > Cart",
            "bold 0",
        ]
    );
}

#[test]
fn a_button_keeps_its_place_when_it_goes_on() {
    let mut sim = start();
    // Only the links and the buttons are stops for Tab: three steps, then the button.
    sim.key(KeyCode::Tab).key(KeyCode::Tab).key(KeyCode::Tab);
    assert_eq!(with(&sim, Modifier::REVERSED), ["支付"]);
    sim.key(KeyCode::Tab);
    assert_eq!(with(&sim, Modifier::REVERSED), ["[off] Bold"]);
    sim.key(KeyCode::Enter);
    assert_eq!(line(&sim, 2), "[on]  Bold  ┌────────────┐  ✕");
    assert_eq!(with(&sim, Modifier::REVERSED), ["[on]  Bold"]);
    assert_eq!(line(&sim, 13), "bold 1");
    // The button without `onPress` is no stop.
    sim.key(KeyCode::Tab);
    assert_eq!(with(&sim, Modifier::REVERSED), ["✕"]);
    // Without the state, no marker.
    sim.key('t');
    assert_eq!(line(&sim, 2), "Bold  ┌──────┐  ✕");
}

#[test]
fn the_marker_follows_the_current_step() {
    let mut sim = start();
    // The marker isn't underlined: that is the link's label.
    assert_eq!(with(&sim, Modifier::UNDERLINED)[0], "CartAddress支付");
    sim.key('s');
    assert_eq!(line(&sim, 0), "Cart  > Address  支付");
    sim.key('s');
    assert_eq!(line(&sim, 0), "Cart  Address  > 支付");
    sim.key(KeyCode::Tab).key(KeyCode::Tab).key(KeyCode::Tab);
    assert_eq!(with(&sim, Modifier::REVERSED), ["> 支付"]);
    sim.key('x');
    assert_eq!(line(&sim, 0), "Cart  Address  支付");
}

#[test]
fn headings_are_bold_and_change_nothing_else() {
    let mut sim = start();
    assert_eq!(
        with(&sim, Modifier::BOLD),
        ["Your order", "Notes for us"],
        "the footer's last region isn't a heading, and light text stays light"
    );
    let before = lines(&sim);
    sim.key('r');
    assert_eq!(lines(&sim), before);
    assert_eq!(with(&sim, Modifier::BOLD), Vec::<String>::new());
}

#[test]
fn a_narrow_screen_keeps_the_markers() {
    // The labels give way first.
    let sim = sized(24);
    assert_eq!(line(&sim, 0), "> Cart  Address  支付");
    assert_eq!(line(&sim, 3), "            │[on]  L…│");
    let sim = sized(9);
    assert_eq!(line(&sim, 0), "> Ca…");
    assert_eq!(line(&sim, 2), "[off]");
}
