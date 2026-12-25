//! The text-inputs fixture on ambit's sim: several lines, passwords and a number (#365), as
//! the terminal draws and edits them.

use std::time::UNIX_EPOCH;

use ambit_tui::style::Modifier;
use ambit_tui::{Key, KeyCode};
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_text_inputs::init;

fn start() -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(init(clock.clone()), clock, 30, 16)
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

/// What the app holds: password, new password, score, the length of the notes, other keys.
fn echo(sim: &Sim<App>) -> String {
    sim.screen()
        .lines()
        .find(|l| l.contains('|'))
        .unwrap_or("")
        .trim()
        .to_string()
}

fn typed(sim: &mut Sim<App>, text: &str) {
    for c in text.chars() {
        sim.key(c);
    }
}

#[test]
fn draws_each_kind() {
    let sim = start();
    assert_eq!(
        screen(&sim).trim_end(),
        [
            "Notes",
            "one",
            "two▓",
            "",
            "Password secret",
            "",
            "",
            "",
            "[ ] Show",
            "",
            "Score",
            "",
            "|||7|0",
        ]
        .join("\n")
    );
}

#[test]
fn several_lines_take_enter_and_move_between_lines() {
    let mut sim = start();
    // The cursor starts at the end; Enter starts a third line, and the field grows.
    sim.key(KeyCode::Enter);
    typed(&mut sim, "three");
    assert!(
        screen(&sim).starts_with("Notes\none\ntwo\nthree▓\n"),
        "{}",
        screen(&sim)
    );
    assert_eq!(echo(&sim), "|||13|0");
    // Up keeps the column (or the end of a shorter line); Home and End stay on the line.
    sim.key(KeyCode::Up);
    sim.key('!');
    assert!(
        screen(&sim).starts_with("Notes\none\ntwo!▓\nthree\n"),
        "{}",
        screen(&sim)
    );
    sim.key(KeyCode::Home);
    sim.key('>');
    sim.key(KeyCode::Up);
    sim.key(KeyCode::End);
    sim.key('.');
    assert!(
        screen(&sim).starts_with("Notes\none.▓\n>two!\nthree\n"),
        "{}",
        screen(&sim)
    );
    // Up on the first line, and Down on the last, go on to the app.
    sim.key(KeyCode::Up);
    assert!(echo(&sim).ends_with("|1"), "{}", echo(&sim));
    sim.key(KeyCode::Down);
    sim.key(KeyCode::Down);
    sim.key(KeyCode::Down);
    assert!(echo(&sim).ends_with("|2"), "{}", echo(&sim));
}

#[test]
fn a_paste_keeps_its_lines_in_several_lines_only() {
    let mut sim = start();
    sim.paste("\r\nthree\r\nfour\tfive");
    assert!(
        screen(&sim).starts_with("Notes\none\ntwo\nthree\nfour five▓\n"),
        "{}",
        screen(&sim)
    );
    // Tab to the password: a line, so the line break is a space.
    sim.key(KeyCode::Tab);
    sim.paste("a\nb");
    assert_eq!(echo(&sim), "a b|||23|0");
}

#[test]
fn a_password_is_dots_until_it_is_shown() {
    let mut sim = start();
    sim.key(KeyCode::Tab);
    typed(&mut sim, "hunter2");
    assert!(
        screen(&sim).contains("Password •••••••▓"),
        "{}",
        screen(&sim)
    );
    sim.key(KeyCode::Tab);
    typed(&mut sim, "ü2");
    assert!(screen(&sim).contains("\n••▓\n"), "{}", screen(&sim));
    assert_eq!(echo(&sim), "hunter2|ü2||7|0");
    // Editing works on the hidden text.
    sim.key(KeyCode::Left);
    sim.key(KeyCode::Backspace);
    assert_eq!(echo(&sim), "hunter2|2||7|0");
    sim.key(KeyCode::Tab);
    sim.key(' ');
    assert!(
        screen(&sim).contains("Password hunter2"),
        "{}",
        screen(&sim)
    );
    assert!(screen(&sim).contains("\n2\n"), "{}", screen(&sim));
}

#[test]
fn a_number_is_a_hint_only() {
    let mut sim = start();
    for _ in 0..4 {
        sim.key(KeyCode::Tab);
    }
    typed(&mut sim, "3a");
    assert_eq!(echo(&sim), "||3a|7|0");
    // Ctrl keys still go to the app.
    sim.key(Key::ctrl('x'));
    assert_eq!(echo(&sim), "||3a|7|1");
}
