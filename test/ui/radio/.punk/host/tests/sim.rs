//! Radio groups on ambit's sim (ADR 0027, amendment "accessible choices"): one stop for Tab, the
//! arrows choose, and markers that need no colour.

use std::time::UNIX_EPOCH;

use ambit_tui::KeyCode;
use ambit_tui::style::Modifier;
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::{App, Colors};
use punk_ui_radio::init;

fn sized(width: u16) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    let app = init(clock.clone()).with_colors(Colors::NoColor);
    Sim::new(app, clock, width, 12)
}

fn start() -> Sim<App> {
    sized(30)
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

/// The reversed cells: the option with the focus.
fn focused(sim: &Sim<App>) -> String {
    let buf = sim.buffer();
    let area = buf.area;
    let mut out = String::new();
    for y in area.y..area.y + area.height {
        for x in area.x..area.x + area.width {
            if buf[(x, y)].modifier.contains(Modifier::REVERSED) {
                out.push_str(buf[(x, y)].symbol());
            }
        }
    }
    out.trim_end().to_string()
}

#[test]
fn shows_what_is_chosen_without_colour() {
    let sim = start();
    assert_eq!(
        lines(&sim),
        [
            "Size",
            "( ) Small",
            "( ) Medium",
            "( ) Large 大大",
            "Locked ( ) One  (*) Two",
            // Of two options with the same value, the first is marked.
            "(*) A ( ) A too ( ) B",
            "size 0",
            "asked 0",
            "twin 0",
            "keys 0",
            "outer 0",
        ]
    );
}

#[test]
fn tab_stops_once_at_each_group() {
    let mut sim = start();
    // Nothing is chosen in the first group: its first option. Then the chosen ones.
    sim.key(KeyCode::Tab);
    assert_eq!(focused(&sim), "( ) Small");
    sim.key(KeyCode::Tab);
    assert_eq!(focused(&sim), "(*) Two");
    sim.key(KeyCode::Tab);
    assert_eq!(focused(&sim), "(*) A");
    sim.key(KeyCode::Tab);
    assert_eq!(focused(&sim), "( ) Small");
    sim.key(KeyCode::BackTab);
    assert_eq!(focused(&sim), "(*) A");
    sim.key(KeyCode::BackTab).key(KeyCode::BackTab);
    assert_eq!(focused(&sim), "( ) Small");
    // Coming by is not choosing.
    assert_eq!(line(&sim, 6), "size 0");
    assert_eq!(line(&sim, 7), "asked 0");
}

#[test]
fn arrows_choose_and_go_round_with_one_message_each() {
    let mut sim = start();
    sim.key(KeyCode::Tab).key(' ');
    assert_eq!(line(&sim, 1), "(*) Small");
    assert_eq!(line(&sim, 6), "size 1");
    // Choosing it again is no news.
    sim.key(' ');
    assert_eq!(line(&sim, 6), "size 1");
    sim.key(KeyCode::Down);
    assert_eq!(focused(&sim), "(*) Medium");
    assert_eq!(line(&sim, 1), "( ) Small");
    sim.key(KeyCode::Right);
    assert_eq!(focused(&sim), "(*) Large 大大");
    assert_eq!(line(&sim, 6), "size 3");
    sim.key(KeyCode::Down);
    assert_eq!(focused(&sim), "(*) Small");
    sim.key(KeyCode::Up);
    assert_eq!(focused(&sim), "(*) Large 大大");
    sim.key(KeyCode::Left);
    assert_eq!(focused(&sim), "(*) Medium");
    assert_eq!(line(&sim, 6), "size 6");
    // The other groups stay as they are, and nobody else hears of these keys.
    assert_eq!(line(&sim, 4), "Locked ( ) One  (*) Two");
    assert_eq!(line(&sim, 9), "keys 0");
    assert_eq!(line(&sim, 10), "outer 0");
    // Enter is not the group's: it goes on to `Events.onKey`.
    sim.key(KeyCode::Enter);
    assert_eq!(line(&sim, 10), "outer 1");
    assert_eq!(line(&sim, 6), "size 6");
}

#[test]
fn the_model_decides_what_is_chosen() {
    let mut sim = start();
    sim.key(KeyCode::Tab).key(KeyCode::Tab).key(KeyCode::Left);
    // The app ignores it: the focus moved, the mark didn't.
    assert_eq!(focused(&sim), "( ) One");
    assert_eq!(line(&sim, 4), "Locked ( ) One  (*) Two");
    assert_eq!(line(&sim, 7), "asked 1");
    sim.key(' ');
    assert_eq!(line(&sim, 7), "asked 2");
    // Back at the chosen one, which is no news; and Tab comes in there again.
    sim.key(KeyCode::Left);
    assert_eq!(focused(&sim), "(*) Two");
    assert_eq!(line(&sim, 7), "asked 2");
    sim.key(KeyCode::Left)
        .key(KeyCode::Tab)
        .key(KeyCode::BackTab);
    assert_eq!(focused(&sim), "(*) Two");
}

#[test]
fn an_option_with_the_chosen_value_sends_nothing() {
    let mut sim = start();
    sim.key('g').key(KeyCode::Right);
    assert_eq!(focused(&sim), "( ) A too");
    sim.key(' ');
    assert_eq!(line(&sim, 8), "twin 0");
    sim.key(KeyCode::Right);
    assert_eq!(line(&sim, 5), "( ) A ( ) A too (*) B");
    assert_eq!(line(&sim, 8), "twin 1");
    sim.key(KeyCode::Left);
    assert_eq!(line(&sim, 5), "(*) A ( ) A too ( ) B");
    assert_eq!(focused(&sim), "( ) A too");
    assert_eq!(line(&sim, 8), "twin 2");
}

#[test]
fn focus_stays_in_a_group_that_changes() {
    let mut sim = start();
    // The last option is chosen, then the app leaves it out: the first one is left to go to.
    sim.key(KeyCode::Tab).key(KeyCode::Up);
    assert_eq!(focused(&sim), "(*) Large 大大");
    sim.key('f');
    assert_eq!(focused(&sim), "( ) Small");
    // With another one chosen, that one.
    let mut sim = start();
    sim.key(KeyCode::Tab).key(KeyCode::Down).key('n');
    assert_eq!(focused(&sim), "( ) Medium");
    assert_eq!(line(&sim, 6), "size 1");
    // An empty group shows its label and is no stop.
    sim.key('e');
    assert_eq!(line(&sim, 0), "Size");
    assert_eq!(line(&sim, 1), "Locked ( ) One  (*) Two");
    assert_eq!(focused(&sim), "(*) Two");
    sim.key(KeyCode::Tab).key(KeyCode::Tab);
    assert_eq!(focused(&sim), "(*) Two");
}

#[test]
fn a_dialog_keeps_the_keys_from_the_group_behind_it() {
    let mut sim = start();
    sim.key(KeyCode::Tab).key(KeyCode::Down);
    assert_eq!(line(&sim, 6), "size 1");
    sim.key('d');
    assert_eq!(focused(&sim), "(*) No");
    sim.key(KeyCode::Tab);
    assert_eq!(focused(&sim), "(*) No");
    sim.key(KeyCode::Up);
    assert_eq!(focused(&sim), "(*) Yes");
    assert_eq!(line(&sim, 6), "size 1");
    assert_eq!(line(&sim, 2), "(*) Medium");
    sim.key(KeyCode::Esc);
    assert_eq!(focused(&sim), "(*) Medium");
}

#[test]
fn a_narrow_screen_keeps_the_markers() {
    let sim = sized(9);
    assert_eq!(line(&sim, 1), "( ) Small");
    assert_eq!(line(&sim, 2), "( ) Medi…");
    // A character of two columns is not cut in half.
    assert_eq!(line(&sim, 3), "( ) Larg…");
    let sim = sized(12);
    assert_eq!(line(&sim, 3), "( ) Large …");
}
