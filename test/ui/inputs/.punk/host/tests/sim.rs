//! The inputs fixture on ambit's sim: buttons, a checkbox, a text input and focus, as ADR 0027
//! draws them.

use std::time::UNIX_EPOCH;

use ambit_tui::style::Modifier;
use ambit_tui::{Key, KeyCode};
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

#[test]
fn in_front_dialog_traps_focus_blocks_background_and_restores_focus() {
    use punk_tui::frame::FocusKey;

    let mut sim = start();
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("plus".into())));

    // Open dialog with Ctrl+d while "plus" is focused.
    sim.key(Key::ctrl('d'));
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));

    // Tab and BackTab wrap strictly inside the dialog.
    sim.key(KeyCode::Tab);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));
    sim.key(KeyCode::Tab);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));
    sim.key(KeyCode::BackTab);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));

    // Global shortcut guard prevents 'x' from incrementing background keys counter.
    sim.key('x');
    assert_eq!(line(&sim, 11), " Keys: 0");

    // Esc closes the dialog and restores focus to "plus".
    sim.key(KeyCode::Esc);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("plus".into())));
    sim.key(KeyCode::Enter);
    assert_eq!(line(&sim, 4), " │ - │ 4 ▓▓▓▓▓");

    // Focus "search", type "abc", open dialog, press Esc:
    // background search's Events.onKey onEsc must NOT fire, and focus restores with text intact.
    sim.key('/');
    sim.keys("abc");
    assert_eq!(line(&sim, 9), " Find abc▓");
    sim.key(Key::ctrl('d'));
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));
    sim.key(KeyCode::Esc);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("search".into())));
    assert_eq!(line(&sim, 9), " Find abc▓");
    sim.keys("!");
    assert_eq!(line(&sim, 9), " Find abc!▓");

    // Confirming with Tab + Enter on "Yes" closes the dialog and restores focus to "search".
    sim.key(Key::ctrl('d'));
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));
    sim.key(KeyCode::Tab);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));
    sim.key(KeyCode::Enter);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("search".into())));
    assert_eq!(line(&sim, 9), " Find abc!▓");
}

#[test]
fn dialog_keeps_focus_when_parent_rows_change() {
    use punk_tui::frame::FocusKey;

    let mut sim = start();
    sim.key(Key::ctrl('d'));
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));
    sim.key(KeyCode::Tab);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));

    // Adding a regular child to the parent column while the un-id'd dialog is open must not
    // change the scope key or reset focus back to "dlg-no".
    sim.key('r');
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));
    sim.key('r');
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));

    // Enter must fire ConfirmDialog (+10, so 3 -> 13), not CloseDialog.
    sim.key(KeyCode::Enter);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("plus".into())));
    assert_eq!(line(&sim, 4), " │ - │ 13 ▓▓▓▓▓");
}

#[test]
fn no_color_resets_colours_and_keeps_modifiers_and_focus() {
    use ambit_tui::style::Color;
    use punk_tui::Colors;
    use punk_tui::frame::FocusKey;

    let clock = SimClock::at(UNIX_EPOCH);
    let mut sim = Sim::new(
        init(clock.clone()).with_colors(Colors::NoColor),
        clock,
        20,
        13,
    );

    let assert_all_reset = |s: &Sim<App>| {
        let buf = s.buffer();
        for y in buf.area.y..buf.area.y + buf.area.height {
            for x in buf.area.x..buf.area.x + buf.area.width {
                let cell = &buf[(x, y)];
                assert_eq!(cell.fg, Color::Reset, "fg not reset at ({x}, {y})");
                assert_eq!(cell.bg, Color::Reset, "bg not reset at ({x}, {y})");
            }
        }
    };

    // Initial screen: colours reset, modifiers kept, focus reversed.
    assert_all_reset(&sim);
    assert!(sim.buffer()[(1, 1)].modifier.contains(Modifier::BOLD));
    assert!(sim.buffer()[(6, 9)].modifier.contains(Modifier::DIM));
    assert_eq!(line(&sim, 4), " │ - │ 3 ▓▓▓▓▓");

    // Tab moves visible reversed focus to checkbox and text-input cursor.
    sim.key(KeyCode::Tab);
    assert_all_reset(&sim);
    assert_eq!(line(&sim, 7), " ▓▓▓ Paused");
    sim.key(KeyCode::Tab);
    assert_all_reset(&sim);
    assert_eq!(line(&sim, 9), " Find ▓");

    // Open confirmDialog (which sets Background.color rgb255 20 20 30):
    // confirm TrueColor actually draws RGB background cells while NoColor resets them.
    let mut color_sim = start();
    color_sim.key(Key::ctrl('d'));
    let has_rgb_bg = {
        let buf = color_sim.buffer();
        (buf.area.y..buf.area.y + buf.area.height).any(|y| {
            (buf.area.x..buf.area.x + buf.area.width)
                .any(|x| buf[(x, y)].bg == Color::Rgb(20, 20, 30))
        })
    };
    assert!(has_rgb_bg, "TrueColor dialog should draw RGB background");

    sim.key(Key::ctrl('d'));
    assert_all_reset(&sim);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-no".into())));
    let (dx, dy, dw, dh) = sim.app().rect_of("dlg-no").unwrap();
    assert!(
        sim.buffer()[(dx as u16, dy as u16)]
            .modifier
            .contains(Modifier::REVERSED)
    );
    assert!(dw > 0 && dh > 0);

    sim.key(KeyCode::Tab);
    assert_all_reset(&sim);
    assert_eq!(sim.app().focused(), Some(&FocusKey::Id("dlg-yes".into())));
    let (yx, yy, _, _) = sim.app().rect_of("dlg-yes").unwrap();
    assert!(
        sim.buffer()[(yx as u16, yy as u16)]
            .modifier
            .contains(Modifier::REVERSED)
    );
}
