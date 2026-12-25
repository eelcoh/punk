//! The links fixture on ambit's sim (#364): a link is underlined and takes focus, Enter hands
//! an allowed URL to the program, and an image is its description.

use std::sync::{Arc, Mutex};
use std::time::UNIX_EPOCH;

use ambit_tui::KeyCode;
use ambit_tui::style::Modifier;
use ambit_tui_sim::{Sim, SimClock};
use punk_tui::App;
use punk_ui_links::{init, links};

/// The app on the sim, with the URLs `on_link` was given.
fn start() -> (Sim<App>, Arc<Mutex<Vec<String>>>) {
    let clock = SimClock::at(UNIX_EPOCH);
    let followed = Arc::new(Mutex::new(Vec::new()));
    let seen = followed.clone();
    let app = init(clock.clone()).on_link(links(), move |url| {
        seen.lock().unwrap().push(url.to_string())
    });
    (Sim::new(app, clock, 30, 10), followed)
}

fn lines(sim: &Sim<App>) -> Vec<String> {
    sim.screen()
        .lines()
        .map(|l| l.trim_end().to_string())
        .collect()
}

/// The cell where `text` starts on the screen.
fn find(sim: &Sim<App>, text: &str) -> (u16, u16) {
    for (y, line) in lines(sim).iter().enumerate() {
        if let Some(at) = line.find(text) {
            let x = line[..at].chars().count();
            return (x as u16, y as u16);
        }
    }
    panic!("{text:?} is not on the screen:\n{}", sim.screen());
}

#[test]
fn links_are_underlined_text_and_an_image_is_its_description() {
    let (sim, _) = start();
    assert_eq!(
        lines(&sim)[..6].join("\n"),
        "Wikipedia\nMail\nHome\nEvil\nA logo\nend"
    );
    let buf = sim.buffer();
    let underlined = |text: &str| {
        buf[find(&sim, text)]
            .modifier
            .contains(Modifier::UNDERLINED)
    };
    assert!(underlined("Wikipedia"));
    assert!(underlined("Evil"));
    assert!(!underlined("A logo"));
    assert!(!underlined("end"));
}

#[test]
fn enter_hands_an_allowed_url_to_the_program() {
    let (mut sim, followed) = start();
    // Links take focus in order; Enter and Space follow the focused one.
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Enter);
    sim.key(KeyCode::Tab);
    sim.key(' ');
    assert_eq!(
        *followed.lock().unwrap(),
        [
            "https://en.wikipedia.org/wiki/Punk_rock",
            "mailto:info@example.com"
        ]
    );
}

#[test]
fn a_fragment_route_and_a_url_punk_toml_does_not_allow_do_nothing() {
    let (mut sim, followed) = start();
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Enter);
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Enter);
    assert!(followed.lock().unwrap().is_empty());
    assert_eq!(
        links(),
        punk_tui::Links::new(&["https://en.wikipedia.org"], true)
    );
}

#[test]
fn without_on_link_a_link_does_nothing() {
    let clock = SimClock::at(UNIX_EPOCH);
    let mut sim = Sim::new(init(clock.clone()), clock, 30, 10);
    sim.key(KeyCode::Tab);
    sim.key(KeyCode::Enter);
    assert!(lines(&sim)[0].starts_with("Wikipedia"));
}
