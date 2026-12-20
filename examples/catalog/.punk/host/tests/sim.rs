//! The catalog on ambit's sim, with fake host commands: the catalog comes a page at a time, a
//! broken page is shown and read again, and the marked files are copied with progress. The
//! sim runs host work at once: a job's progress arrives, in order, before its result.

use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use ambit_tui_sim::{Sim, SimClock};
use punk_catalog::{Commands, WithCommands, init};
use punk_tui::{App, Cancel, Job};

const FILES: [(&str, u64); 5] = [
    ("a.txt", 10),
    ("b.png", 2048),
    ("c.mp4", 3 * 1024 * 1024),
    ("d.txt", 1),
    ("e.txt", 5),
];

/// Pages of two files; the page from `fail_at` fails once.
#[derive(Clone, Default)]
struct Fake {
    pages: Arc<Mutex<Vec<u64>>>,
    copies: Arc<Mutex<Vec<String>>>,
    fail_at: Arc<Mutex<Option<u64>>>,
}

impl Commands for Fake {
    fn catalog_page(&self, arg: &str, _: &Cancel) -> Result<String, String> {
        let from: u64 = arg
            .trim_start_matches("{\"from\":")
            .trim_end_matches('}')
            .parse()
            .unwrap();
        self.pages.lock().unwrap().push(from);
        if self
            .fail_at
            .lock()
            .unwrap()
            .take_if(|at| *at == from)
            .is_some()
        {
            return Err("the disk went away".to_string());
        }
        let entries: Vec<String> = FILES
            .iter()
            .skip(from as usize)
            .take(2)
            .map(|(name, size)| format!("{{\"name\":\"{name}\",\"size\":{size}}}"))
            .collect();
        let more = from + 2 < FILES.len() as u64;
        Ok(format!(
            "{{\"entries\":[{}],\"more\":{more}}}",
            entries.join(",")
        ))
    }

    fn files_copy(&self, arg: &str, job: &Job) -> Result<String, String> {
        self.copies.lock().unwrap().push(arg.to_string());
        let total = arg.matches(".txt").count() + arg.matches(".png").count();
        for done in 1..=total {
            job.progress(format!("{{\"done\":{done},\"total\":{total}}}"));
        }
        Ok(format!("{{\"copied\":{total}}}"))
    }
}

fn start(fake: &Fake) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(
        init(clock.clone()).with_commands(fake.clone()),
        clock,
        50,
        10,
    )
}

fn lines(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .collect()
}

/// The status line, above the keys.
fn status(sim: &Sim<App>) -> String {
    lines(sim)[8].clone()
}

#[test]
fn reads_the_catalog_a_page_at_a_time() {
    let fake = Fake::default();
    let sim = start(&fake);
    assert_eq!(*fake.pages.lock().unwrap(), [0, 2, 4]);
    assert_eq!(
        lines(&sim),
        [
            "Catalog",
            "┌ 5 files ───────────────────────────────────────┐",
            "│  a.txt                                     10 B│",
            "│  b.png                                    2 KiB│",
            "│  c.mp4                                    3 MiB│",
            "│  d.txt                                      1 B│",
            "│  e.txt                                      5 B│",
            "└────────────────────────────────────────────────┘",
            "",
            "Space mark · c copy · x stop · r reread · q quit",
        ]
    );
}

#[test]
fn a_broken_page_is_shown_and_r_reads_on() {
    let fake = Fake {
        fail_at: Arc::new(Mutex::new(Some(2))),
        ..Fake::default()
    };
    let mut sim = start(&fake);
    assert_eq!(
        lines(&sim)[1],
        "┌ 2 files, stopped ──────────────────────────────┐"
    );
    assert_eq!(
        status(&sim),
        "Can't read the catalog: the disk went away. r rea…"
    );
    // The app keeps running: keys still work, and r reads on from the third file.
    sim.key(' ').key('r');
    assert_eq!(*fake.pages.lock().unwrap(), [0, 2, 2, 4]);
    assert_eq!(
        lines(&sim)[1],
        "┌ 5 files ───────────────────────────────────────┐"
    );
    assert_eq!(
        lines(&sim)[2],
        "│✓ a.txt                                     10 B│"
    );
    assert_eq!(status(&sim), "");
}

#[test]
fn r_after_the_last_page_reads_it_all_again() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('r');
    assert_eq!(*fake.pages.lock().unwrap(), [0, 2, 4, 0, 2, 4]);
    assert_eq!(
        lines(&sim)[1],
        "┌ 5 files ───────────────────────────────────────┐"
    );
}

#[test]
fn copies_the_marked_files() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key(' ').key(ambit_tui::KeyCode::Down).key(' ').key('c');
    assert_eq!(
        *fake.copies.lock().unwrap(),
        ["{\"files\":[\"a.txt\",\"b.png\"]}"]
    );
    assert_eq!(status(&sim), "Copied 2 files.");
    // The marks are cleared once the files are copied.
    assert_eq!(
        lines(&sim)[2],
        "│  a.txt                                     10 B│"
    );
}

#[test]
fn copying_nothing_asks_for_marks_and_x_does_nothing() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('c');
    assert_eq!(status(&sim), "Mark files to copy first (Space).");
    sim.key('x');
    assert!(fake.copies.lock().unwrap().is_empty());
}

#[test]
fn without_the_wiring_the_reading_stops_with_why() {
    let clock = SimClock::at(UNIX_EPOCH);
    let mut sim = Sim::new(init(clock.clone()), clock, 80, 10);
    assert_eq!(
        status(&sim),
        "Can't read the catalog: the program has no command \"catalog.page\". r reads on."
    );
    sim.key('q');
    assert!(sim.quit());
}
