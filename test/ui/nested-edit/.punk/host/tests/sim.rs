//! Regression test for #338: repeatedly updates a 9-field record (`EditForm`) nested inside
//! two tag unions (`Overlay` -> `EditDialogState` -> `EditForm`) with heap strings (>23 bytes),
//! a shared string (`bookTitle = title`), and a saving step, checking rendered text.
//!
//! Note: this test currently passes without a fix because #338 has not been reproduced on
//! `eelcoh/roc` `449b116a`; it guards against regressions while #338 stays open as a known issue.

use std::time::UNIX_EPOCH;

use ambit_tui::{Key, KeyCode};
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_nested_edit::init;

fn start(width: u16, height: u16) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(init(clock.clone()), clock, width, height)
}

#[test]
fn nested_edit_form_updates_and_saves_with_heap_strings() {
    let mut sim = start(220, 24);
    for n in 1..=5 {
        let orig_title = format!("Dune Book Title Runtime String Number {n}!");
        let new_title = format!("Revised Title Iteration {n} Exceeding SSO Limit");
        let new_author = format!("Revised Author Iteration {n} Exceeding SSO Limit");
        let new_series = format!("Revised Series Iteration {n} Exceeding SSO Limit");

        // Open overlay, edit all fields (splitting shared bookTitle/title), trigger heap error
        // message, edit title again (clearing message to ""), save, and verify rendered text.
        sim.key('e')
            .key(Key::ctrl('u'))
            .keys(&new_title)
            .key(KeyCode::Down)
            .key(Key::ctrl('u'))
            .keys(&new_author)
            .key(KeyCode::Down)
            .key(Key::ctrl('u'))
            .keys(&new_series)
            .key(KeyCode::Down)
            .key(Key::ctrl('u'))
            .keys("2")
            .key(Key::ctrl('e'));

        let errored = sim.screen();
        assert!(
            errored.contains(&format!("Correct: {orig_title} (b{n})")),
            "iter {n} error header:\n{errored}"
        );
        assert!(
            errored.contains("msg=Save failed: runtime error message exceeding twenty four bytes."),
            "iter {n} error message:\n{errored}"
        );

        sim.key(Key::ctrl('s'));
        let saved_open = sim.screen();
        assert!(
            saved_open.contains(&format!("Correct: {orig_title} (b{n})")),
            "iter {n} saved header:\n{saved_open}"
        );
        assert!(
            saved_open.lines().any(|line| line.trim() == "msg="),
            "iter {n} message cleared:\n{saved_open}"
        );

        sim.key(KeyCode::Esc);
        let closed = sim.screen();
        let expected_status =
            format!("saving:b{n}|{orig_title}|{new_title}|{new_author}|{new_series}|2");
        assert!(
            closed.contains(&expected_status),
            "iter {n} expected `{expected_status}` in:\n{closed}"
        );
    }
}

#[test]
fn nested_edit_form_preserves_aliased_title_when_editing_other_field() {
    let mut sim = start(220, 24);
    let orig_title = "Dune Book Title Runtime String Number 1!";
    let new_author = "Unchanged Title Aliased Author Exceeding SSO Limit";

    // Do not clear or edit title: `bookTitle` and `title` share the same heap allocation.
    sim.key('e')
        .key(KeyCode::Down)
        .key(Key::ctrl('u'))
        .keys(new_author)
        .key(Key::ctrl('s'));

    let open = sim.screen();
    assert!(
        open.contains(&format!("Correct: {orig_title} (b1)")),
        "open:\n{open}"
    );

    sim.key(KeyCode::Esc);
    let closed = sim.screen();
    assert!(
        closed.contains(&format!(
            "saving:b1|{orig_title}|{orig_title}|{new_author}|"
        )),
        "closed:\n{closed}"
    );

    // Trigger empty-title validation message (>23 bytes) and reopen cleanly.
    sim.key('e').key(Key::ctrl('u')).key(Key::ctrl('s'));
    assert!(
        sim.screen()
            .contains("msg=A book needs a title exceeding twenty four bytes."),
        "{}",
        sim.screen()
    );
    sim.key(KeyCode::Esc);
}
