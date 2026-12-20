//! The library view on ambit's sim: keys in, the screen out as text. The same behaviour as
//! crossload's library list: sorting, marking and searching.

use std::time::UNIX_EPOCH;

use ambit_caps_sim::SimDir;
use ambit_tui::style::{Color, Modifier};
use ambit_tui::{Key, KeyCode};
use ambit_tui_sim::{Sim, SimClock};
use std::sync::{Arc, Mutex};

use punk_library::{Commands, WithCommands};
use punk_tui::{App, Job};

const LIBRARY: &str = include_str!("../../../library.json");

fn start(folder: SimDir) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(punk_library::init(folder, clock.clone()), clock, 60, 13)
}

fn library() -> (SimDir, Sim<App>) {
    let folder = SimDir::new();
    folder.file("library.json", LIBRARY);
    (folder.clone(), start(folder))
}

/// The titles in the list, top to bottom.
fn titles(sim: &Sim<App>) -> Vec<String> {
    rows(sim).into_iter().map(|(_, title)| title).collect()
}

/// The list's rows: the mark and the title (skipping the pinned table header on line 3).
fn rows(sim: &Sim<App>) -> Vec<(char, String)> {
    sim.screen()
        .lines()
        .skip(4)
        .filter_map(|l| l.strip_prefix('│'))
        .filter_map(|l| {
            let mark = l.chars().next()?;
            let title: String = l.chars().skip(8).collect();
            let title = title.split("  ").next()?.trim().to_string();
            (!title.is_empty()).then_some((mark, title))
        })
        .collect()
}

/// Line `n` of the screen, with the text input's cursor (a reversed cell) shown as `▏`.
fn line(sim: &Sim<App>, n: u16) -> String {
    let buf = sim.buffer();
    (0..buf.area.width)
        .map(|x| {
            let cell = &buf[(x, n)];
            if cell.modifier.contains(Modifier::REVERSED) {
                "▏".to_string()
            } else {
                cell.symbol().to_string()
            }
        })
        .collect::<String>()
        .trim_end()
        .to_string()
}

/// The title of the highlighted row: the one drawn in the selection's colours.
fn highlighted(sim: &Sim<App>) -> Option<String> {
    let buf = sim.buffer();
    let screen = sim.screen();
    let lines: Vec<&str> = screen.lines().collect();
    (4..buf.area.height).find_map(|y| {
        let selected = buf[(10, y)].bg == Color::Rgb(0, 95, 135);
        selected.then(|| {
            let title: String = lines[y as usize].chars().skip(9).collect();
            title.split("  ").next().unwrap_or("").trim().to_string()
        })
    })
}

#[test]
fn shows_the_books_sorted_by_title() {
    let (_, sim) = library();
    assert_eq!(
        sim.screen(),
        [
            "Crossload · Books",
            "All books  6 of 6 · title ↑",
            "┌ Library · 6 ─────────────────────────────────────────────┐",
            "│  L K C Title                         Author              │",
            "│  · ● · A Wizard of Earthsea          Ursula K. Le Guin   │",
            "│  ● · · Children of Time              Adrian Tchaikovsky  │",
            "│  ● ● · Dune                          Frank Herbert       │",
            "│  ● ● ● Piranesi                      Susanna Clarke      │",
            "│  ● · · Slow Horses                   Mick Herron         │",
            "│  ● · ● The Left Hand of Darkness     Ursula K. Le Guin   │",
            "└──────────────────────────────────────────────────────────┘",
            "",
            "Space mark · a all · s sort · / search · c copy · q quit",
        ]
        .join("\n")
    );
    assert_eq!(highlighted(&sim).as_deref(), Some("A Wizard of Earthsea"));
}

#[test]
fn sorting_cycles_and_keeps_the_highlighted_book() {
    let (_, mut sim) = library();
    sim.key(KeyCode::Down).key('j');
    assert_eq!(highlighted(&sim).as_deref(), Some("Dune"));

    sim.key('s');
    assert!(sim.screen().contains("· author ↑"));
    assert_eq!(
        titles(&sim),
        [
            "Children of Time",
            "Dune",
            "Slow Horses",
            "Piranesi",
            "A Wizard of Earthsea",
            "The Left Hand of Darkness"
        ]
    );
    assert_eq!(highlighted(&sim).as_deref(), Some("Dune"));

    sim.key('s');
    assert!(sim.screen().contains("· series ↑"));
    // A book without a series comes first; then by series.
    assert_eq!(
        titles(&sim),
        [
            "Piranesi",
            "Children of Time",
            "Dune",
            "A Wizard of Earthsea",
            "The Left Hand of Darkness",
            "Slow Horses"
        ]
    );
    assert_eq!(highlighted(&sim).as_deref(), Some("Dune"));

    sim.key('s');
    assert!(sim.screen().contains("· title ↑"));
    assert_eq!(titles(&sim)[0], "A Wizard of Earthsea");
}

#[test]
fn moving_stays_inside_the_list() {
    let (_, mut sim) = library();
    sim.key(KeyCode::Up).key('k');
    assert_eq!(highlighted(&sim).as_deref(), Some("A Wizard of Earthsea"));
    sim.key(KeyCode::End);
    assert_eq!(
        highlighted(&sim).as_deref(),
        Some("The Left Hand of Darkness")
    );
    sim.key(KeyCode::Down).key(KeyCode::PageDown);
    assert_eq!(
        highlighted(&sim).as_deref(),
        Some("The Left Hand of Darkness")
    );
    sim.key(KeyCode::PageUp);
    assert_eq!(highlighted(&sim).as_deref(), Some("A Wizard of Earthsea"));
    sim.key(KeyCode::Down).key(KeyCode::Home);
    assert_eq!(highlighted(&sim).as_deref(), Some("A Wizard of Earthsea"));
}

#[test]
fn space_marks_and_unmarks_the_highlighted_book() {
    let (_, mut sim) = library();
    sim.key('j').key(' ');
    assert_eq!(rows(&sim)[1], ('✓', "Children of Time".to_string()));
    assert!(sim.screen().contains("✓ 1 marked"));
    sim.key(' ');
    assert_eq!(rows(&sim)[1], (' ', "Children of Time".to_string()));
    assert!(!sim.screen().contains("marked"));
}

#[test]
fn a_marks_every_book_shown_then_clears_them() {
    let (_, mut sim) = library();
    sim.key('/').keys("guin").key(KeyCode::Esc).key('a');
    assert_eq!(
        rows(&sim),
        [
            ('✓', "A Wizard of Earthsea".to_string()),
            ('✓', "The Left Hand of Darkness".to_string())
        ]
    );
    assert!(sim.screen().contains("✓ 2 marked"));
    sim.key('a');
    assert!(rows(&sim).iter().all(|(mark, _)| *mark == ' '));
}

#[test]
fn marked_books_stay_marked_when_a_search_hides_them() {
    let (_, mut sim) = library();
    sim.key('j').key('j').key(' ');
    sim.key('/').keys("earthsea").key(KeyCode::Enter);
    assert_eq!(titles(&sim), ["A Wizard of Earthsea"]);
    assert!(sim.screen().contains("✓ 1 marked"));
    sim.key('/').key(Key::ctrl('u')).key(KeyCode::Enter);
    assert_eq!(rows(&sim)[2], ('✓', "Dune".to_string()));
}

#[test]
fn search_matches_any_field_or_the_one_named() {
    let (_, mut sim) = library();
    sim.key('/').keys("le guin");
    // The search is a text input: `/` focuses it, and it shows its cursor.
    assert_eq!(line(&sim, 1), "/ le guin▏");
    assert_eq!(
        titles(&sim),
        ["A Wizard of Earthsea", "The Left Hand of Darkness"]
    );
    assert!(sim.screen().contains("Library · 2 of 6"));

    sim.key(Key::ctrl('u')).keys("title:dark");
    assert_eq!(titles(&sim), ["The Left Hand of Darkness"]);

    sim.key(Key::ctrl('u')).keys("series:slough");
    assert_eq!(titles(&sim), ["Slow Horses"]);

    // Backspace takes off one character; Esc leaves the search and keeps it.
    sim.key(KeyCode::Backspace)
        .key(KeyCode::Backspace)
        .key(KeyCode::Backspace);
    assert_eq!(line(&sim, 1), "/ series:slo▏");
    // Left moves the cursor in the text; Up and Down still move in the list.
    // (the cursor's cell shows as `▏`, here on the `o`).
    sim.key(KeyCode::Left).key('w');
    assert_eq!(line(&sim, 1), "/ series:slw▏");
    assert_eq!(titles(&sim), Vec::<String>::new());
    sim.key(KeyCode::Backspace).key(KeyCode::Down);
    assert_eq!(titles(&sim), ["Slow Horses"]);
    sim.key(KeyCode::Esc);
    assert_eq!(
        sim.screen().lines().nth(1),
        Some("All books · matching series:slo  1 of 6 · title ↑")
    );
    // Out of the search, keys are commands again: q quits.
    sim.key('q');
    assert!(sim.quit());
}

#[test]
fn r_reads_the_library_again() {
    let (folder, mut sim) = library();
    folder.file(
        "library.json",
        r#"[{ "id": "a", "title": "Anathem", "author": "Neal Stephenson", "on": ["kobo"] }]"#,
    );
    assert_eq!(titles(&sim).len(), 6);
    sim.key('r');
    assert_eq!(titles(&sim), ["Anathem"]);
}

#[test]
fn says_so_when_the_library_cant_be_read() {
    let sim = start(SimDir::new());
    assert!(
        sim.screen().contains("The library can't be read:"),
        "{}",
        sim.screen()
    );
    let folder = SimDir::new();
    folder.file("library.json", "[{ \"title\": 3 }]");
    let sim = start(folder);
    assert!(
        sim.screen().contains("The library can't be read:"),
        "{}",
        sim.screen()
    );
}

#[test]
fn q_esc_and_ctrl_c_quit() {
    for key in [Key::from('q'), Key::from(KeyCode::Esc), Key::ctrl('c')] {
        let (_, mut sim) = library();
        sim.key(key);
        assert!(sim.quit(), "{key:?}");
    }
}

#[test]
fn the_list_follows_a_narrower_screen() {
    let (_, mut sim) = library();
    sim.resize(40, 13);
    assert_eq!(
        sim.screen().lines().nth(3),
        Some("│  L K C Title             Author      │")
    );
    assert_eq!(
        sim.screen().lines().nth(4),
        Some("│  · ● · A Wizard of Eart… Ursula K. L…│")
    );
}

#[test]
fn header_stays_pinned_when_scrolling_the_library() {
    let (_, mut sim) = library();
    sim.resize(60, 10);
    sim.key(KeyCode::End);
    let screen = sim.screen();
    let lines: Vec<&str> = screen.lines().collect();
    assert_eq!(
        lines[3],
        "│  L K C Title                         Author              │"
    );
    assert!(
        lines[4..7]
            .iter()
            .any(|l| l.contains("The Left Hand of Darkness")),
        "last book scrolled into sight below header: {screen}"
    );
}

#[test]
fn the_app_gives_back_what_it_allocates() {
    let (_, mut sim) = library();
    let step = |sim: &mut Sim<App>| {
        sim.key('j')
            .key(' ')
            .key('s')
            .key('/')
            .keys("du")
            .key(KeyCode::Esc);
    };
    step(&mut sim);
    let before = punk_tui::thread_live_bytes();
    for _ in 0..50 {
        step(&mut sim);
    }
    // The model holds the same after each round (the marks toggle back and forth), so what the
    // app holds may only differ by what one round leaves behind.
    let grown = punk_tui::thread_live_bytes() - before;
    assert!(
        grown.abs() < 4096,
        "the app holds {grown} bytes more after 50 rounds"
    );
}

/// The copying, faked: it writes down what it was asked, reports progress per book, and copies
/// all of them, or fails when `fail` is set.
#[derive(Clone, Default)]
struct Kobo {
    asked: Arc<Mutex<Vec<String>>>,
    fail: bool,
}

impl Commands for Kobo {
    fn books_copy(&self, arg: &str, job: &Job) -> Result<String, String> {
        self.asked.lock().unwrap().push(arg.to_string());
        if self.fail {
            return Err("the Kobo is not connected".to_string());
        }
        let total = arg.matches(".epub").count();
        for done in 1..=total {
            job.progress(format!("{{\"done\":{done},\"total\":{total}}}"));
        }
        Ok(format!("{{\"copied\":{total}}}"))
    }
}

fn with_kobo(kobo: &Kobo) -> Sim<App> {
    let folder = SimDir::new();
    folder.file("library.json", LIBRARY);
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(
        punk_library::init(folder, clock.clone()).with_commands(kobo.clone()),
        clock,
        60,
        13,
    )
}

#[test]
fn copies_the_marked_books_to_the_kobo() {
    let kobo = Kobo::default();
    let mut sim = with_kobo(&kobo);
    // Children of Time and Slow Horses are only on the computer.
    sim.key('j')
        .key(' ')
        .key('j')
        .key('j')
        .key('j')
        .key(' ')
        .key('c');
    assert_eq!(
        *kobo.asked.lock().unwrap(),
        ["{\"books\":[\"books/children-of-time.epub\",\"books/slow-horses.epub\"]}"]
    );
    assert_eq!(line(&sim, 11), "Copied 2 books to the Kobo.");
    assert_eq!(rows(&sim)[1], (' ', "Children of Time".to_string()));
    let screen = sim.screen();
    let lines: Vec<&str> = screen.lines().collect();
    assert_eq!(
        lines[5],
        "│  ● ● · Children of Time              Adrian Tchaikovsky  │"
    );
    assert_eq!(
        lines[8],
        "│  ● ● · Slow Horses                   Mick Herron         │"
    );
    // The marks are cleared: the books are where they were asked to go.
    assert!(!line(&sim, 1).contains("marked"));
}

#[test]
fn copying_nothing_asks_for_marks_first() {
    let kobo = Kobo::default();
    let mut sim = with_kobo(&kobo);
    sim.key('c').key('x');
    assert!(kobo.asked.lock().unwrap().is_empty());
    assert_eq!(line(&sim, 11), "Mark the books to copy first (Space).");
}

#[test]
fn a_failed_copy_says_why_and_keeps_the_marks() {
    let kobo = Kobo {
        fail: true,
        ..Kobo::default()
    };
    let mut sim = with_kobo(&kobo);
    sim.key(' ').key('c');
    assert_eq!(line(&sim, 11), "Copying failed: the Kobo is not connected");
    assert!(line(&sim, 1).contains("1 marked"));
}

#[test]
fn without_the_wiring_the_copy_fails() {
    let (_, mut sim) = library();
    sim.key(' ').key('c');
    assert_eq!(
        line(&sim, 11),
        "Copying failed: the program has no command \"books.copy\""
    );
}
