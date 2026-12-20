//! The commands fixture on ambit's sim (ADR 0028): host commands and jobs against fake
//! handlers. The sim runs work inline and delivers its progress, in order, before its result.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use ambit_tui_sim::{Sim, SimClock};
use punk_tui::commands::Kind;
use punk_tui::{App, Cancel, Handlers, Job};
use punk_ui_commands::init;

/// Fake handlers: they count their calls, and write down the arguments they got.
#[derive(Clone, Default)]
struct Fake {
    calls: Arc<AtomicUsize>,
    args: Arc<Mutex<Vec<String>>>,
}

fn count(arg: &str) -> u32 {
    arg.trim_start_matches("{\"count\":")
        .trim_end_matches('}')
        .trim()
        .parse()
        .unwrap()
}

impl Handlers for Fake {
    fn kind(&self, name: &str) -> Option<Kind> {
        match name {
            "echo.upper" | "echo.broken" => Some(Kind::default()),
            "files.copy" => Some(Kind {
                progress: true,
                serial: false,
            }),
            "device.write" => Some(Kind {
                progress: true,
                serial: true,
            }),
            _ => None,
        }
    }

    fn run(&self, name: &str, arg: &str, _: &Cancel) -> Result<String, String> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        self.args.lock().unwrap().push(arg.to_string());
        match name {
            "echo.upper" => {
                let text = arg.split('"').nth(3).unwrap_or("");
                Ok(format!("{{\"text\":\"{}\"}}", text.to_uppercase()))
            }
            "echo.broken" => Ok("not json".to_string()),
            _ => Err("no such command".to_string()),
        }
    }

    fn run_job(&self, _: &str, arg: &str, job: &Job) -> Result<String, String> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        self.args.lock().unwrap().push(arg.to_string());
        let n = count(arg);
        for done in 1..=n {
            if job.cancelled() {
                return Err("stopped".to_string());
            }
            job.progress(format!("{{\"done\":{done}}}"));
        }
        Ok(format!("{{\"copied\":{n}}}"))
    }
}

fn start(fake: &Fake) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    Sim::new(
        init(clock.clone()).with_commands(fake.clone()),
        clock,
        40,
        12,
    )
}

fn log(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

#[test]
fn a_typed_command_round_trips() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('u');
    assert_eq!(log(&sim), ["echo ok HI"]);
    assert_eq!(*fake.args.lock().unwrap(), ["{\"text\":\"hi\"}"]);
}

#[test]
fn a_reply_that_does_not_decode_is_a_bad_reply() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('b');
    assert_eq!(log(&sim), ["echo bad reply"]);
}

#[test]
fn progress_is_coalesced_and_done_comes_once_after_it() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('c');
    // Five progress messages while the app was busy: it sees the newest, then the result.
    assert_eq!(log(&sim), ["copy progress 5", "copy done 5"]);
}

#[test]
fn cancel_while_progress_is_delivered_ends_the_job_at_once() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    // The app cancels when it sees progress 5: it gets `Done (Err Cancelled)` at once, and the
    // run's own result is dropped.
    sim.key('k');
    assert_eq!(log(&sim), ["copy progress 5", "copy cancelled"]);
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('x');
    assert!(
        log(&sim).is_empty(),
        "cancelling a key with no job does nothing"
    );
}

#[test]
fn starting_a_key_again_supersedes_the_old_run() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('d');
    // The first run was cancelled before it started: only the second reports.
    assert_eq!(log(&sim), ["copy progress 4", "copy done 4"]);
}

#[test]
fn a_cancelled_queued_serial_run_never_starts() {
    let fake = Fake::default();
    let mut sim = start(&fake);
    sim.key('w');
    assert_eq!(log(&sim), ["write cancelled"]);
    assert_eq!(fake.calls.load(Ordering::Relaxed), 0);
}

#[test]
fn a_command_the_wiring_lacks_fails() {
    let clock = SimClock::at(UNIX_EPOCH);
    let mut sim = Sim::new(init(clock.clone()), clock, 70, 12);
    sim.key('u');
    assert_eq!(
        log(&sim),
        ["echo failed: the program has no command \"echo.upper\""]
    );
}
