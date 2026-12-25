//! The time fixture on ambit's sim: the zone the program gives the app (#365), on both sides of
//! a change to summer time, and UTC when it gives none.

use std::time::UNIX_EPOCH;

use ambit_tui_sim::{Sim, SimClock};
use punk_tui::{App, Zone};
use punk_ui_time::init;

fn start(zone: Option<Zone>) -> Sim<App> {
    let clock = SimClock::at(UNIX_EPOCH);
    let app = init(clock.clone());
    let app = match zone {
        Some(z) => app.with_zone(&z),
        None => app,
    };
    Sim::new(app, clock, 60, 8)
}

fn lines(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .filter(|l| !l.is_empty())
        .collect()
}

/// Central European time in 2026: summer time from 29 March 01:00 to 25 October 01:00 UTC.
fn cet() -> Zone {
    Zone {
        offset: 60,
        eras: vec![(29_579_100, 120), (29_881_500, 60)],
    }
}

#[test]
fn the_zone_the_program_gives() {
    let sim = start(Some(cet()));
    assert_eq!(
        lines(&sim),
        [
            "Thu 2026-01-15 13:00:00 | Thu 2026-01-15 12:00:00",
            "Sun 2026-03-29 01:59:00 | Sun 2026-03-29 00:59:00",
            "Sun 2026-03-29 03:00:00 | Sun 2026-03-29 01:00:00",
            "Wed 2026-07-15 14:00:00 | Wed 2026-07-15 12:00:00",
            "Sun 2026-10-25 02:59:00 | Sun 2026-10-25 00:59:00",
            "Sun 2026-10-25 02:00:00 | Sun 2026-10-25 01:00:00",
        ]
    );
}

#[test]
fn utc_when_the_program_gives_none() {
    let sim = start(None);
    assert_eq!(
        lines(&sim)[0],
        "Thu 2026-01-15 12:00:00 | Thu 2026-01-15 12:00:00"
    );
}

#[test]
fn a_zone_from_the_machine() {
    let Ok(bytes) = std::fs::read("/usr/share/zoneinfo/America/New_York") else {
        return;
    };
    let sim = start(Zone::from_tzif(&bytes));
    let lines = lines(&sim);
    assert_eq!(
        lines[0],
        "Thu 2026-01-15 07:00:00 | Thu 2026-01-15 12:00:00"
    );
    assert_eq!(
        lines[3],
        "Wed 2026-07-15 08:00:00 | Wed 2026-07-15 12:00:00"
    );
}
