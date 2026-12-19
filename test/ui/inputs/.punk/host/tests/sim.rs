//! The inputs fixture on ambit's sim: buttons, a checkbox, a text input and focus, as ADR 0027
//! draws them.

use std::time::UNIX_EPOCH;

use ambit_tui::KeyCode;
use ambit_tui::style::Modifier;
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_inputs::init;

fn start() -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(init(clock.clone()), clock, 20, 13)
}

/// The screen with the reversed cells (focus, cursor) shown as `▓`.
fn screen(sim: &Sim<App>) -> String {
    let buf = sim.buffer();
    let area = buf.area;
    (area.y..area.y + area.height)
        .map(|y| {
            (area.x..area.x + area.width)
                .map(|x| {
                    let cell = &buf[(x, y)];
                    if cell.modifier.contains(Modifier::REVERSED) {
                        "▓".to_string()
                    } else {
                        cell.symbol().to_string()
                    }
                })
                .collect::<String>()
                .trim_end()
                .to_string()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn line(sim: &Sim<App>, n: usize) -> String {
    screen(sim).lines().nth(n).unwrap_or("").to_string()
}

#[test]
fn draws_the_example_of_the_adr() {
    let sim = start();
    assert_eq!(
        screen(&sim),
        [
            "",
            " Counter",
            "",
            " ┌───┐   ▓▓▓▓▓",
            " │ - │ 3 ▓▓▓▓▓",
            " └───┘   ▓▓▓▓▓",
            "",
            " [x] Paused",
            "",
            " Find type here",
            "",
            " Keys: 0",
            "",
        ]
        .join("\n")
    );
    assert_eq!(sim.screen().lines().nth(4), Some(" │ - │ 3 │ + │"));
}

#[test]
fn enter_and_space_press_the_focused_button() {
    let mut sim = start();
    sim.key(KeyCode::Enter);
    assert_eq!(line(&sim, 4), " │ - │ 4 ▓▓▓▓▓");
    sim.key(' ');
    assert_eq!(line(&sim, 4), " │ - │ 5 ▓▓▓▓▓");
    // Keys the button doesn't use go on to `Sub.onKey`.
    sim.key('x');
    assert_eq!(line(&sim, 11), " Keys: 1");
}

#[test]
fn tab_moves_focus_in_tree_order_and_round() {
    let mut sim = start();
    sim.key(KeyCode::Tab);
    assert_eq!(line(&sim, 7), " ▓▓▓ Paused");
    assert_eq!(line(&sim, 4), " │ - │ 3 │ + │");
    sim.key(' ');
    assert_eq!(line(&sim, 7), " ▓▓▓ Paused");
    assert!(
        sim.screen()
            .lines()
            .nth(7)
            .unwrap()
            .starts_with(" [ ] Paused")
    );
    sim.key(KeyCode::Tab);
    // The text input shows its cursor, and no placeholder while it has focus.
    assert_eq!(line(&sim, 9), " Find ▓");
    sim.key(KeyCode::Tab);
    assert_eq!(line(&sim, 4), " ▓▓▓▓▓ 3 │ + │");
    sim.key(KeyCode::Enter);
    assert_eq!(line(&sim, 4), " ▓▓▓▓▓ 2 │ + │");
    sim.key(KeyCode::BackTab);
    assert_eq!(line(&sim, 9), " Find ▓");
    // Tab is never a key for `Sub.onKey` while something can take focus.
    assert_eq!(line(&sim, 11), " Keys: 0");
}

#[test]
fn a_text_input_is_edited_where_it_is() {
    let mut sim = start();
    sim.key('/');
    sim.keys("hello");
    assert_eq!(line(&sim, 9), " Find hello▓");
    sim.key(KeyCode::Left)
        .key(KeyCode::Left)
        .key(KeyCode::Backspace);
    assert_eq!(
        sim.screen().lines().nth(9).unwrap().trim_end(),
        " Find helo"
    );
    assert_eq!(line(&sim, 9), " Find he▓o");
    sim.key(KeyCode::Home).key('>');
    assert_eq!(line(&sim, 9), " Find >▓elo");
    sim.paste("x y");
    assert_eq!(line(&sim, 9), " Find >x y▓elo");
    // Typing went to the input, not to `Sub.onKey`.
    assert_eq!(line(&sim, 11), " Keys: 0");
    // Esc is the input's own `Events.onKey`: it clears the text.
    sim.key(KeyCode::Esc);
    assert_eq!(line(&sim, 9), " Find ▓");
    sim.key(KeyCode::Tab);
    assert_eq!(line(&sim, 9), " Find type here");
}

#[test]
fn a_long_text_scrolls_to_keep_the_cursor_in_sight() {
    let mut sim = start();
    sim.key('/');
    sim.keys("abcdefghijklmnopqrstuvwxyz");
    // 13 columns: 12 letters and the cursor.
    assert_eq!(line(&sim, 9), " Find opqrstuvwxyz▓");
}
