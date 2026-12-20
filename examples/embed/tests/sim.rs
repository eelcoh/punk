//! Simulation tests for `embed-demo` covering first-run setup, CLI overrides, saving settings
//! and restarting, and a workspace capability that disappears mid-run.

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::UNIX_EPOCH;

use ambit_tui::KeyCode;
use ambit_tui_sim::{Sim, SimClock};
use embed_demo::{CliArgs, FileSettings, build_app, load_settings, save_settings_atomic};
use punk_tui::App;

fn temp_dir(name: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("punk-embed-{name}-{}-{n}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn sim_for(cli: &CliArgs) -> (Sim<App>, std::sync::Arc<std::sync::atomic::AtomicBool>) {
    let clock = SimClock::at(UNIX_EPOCH);
    let (app, restart) = build_app(cli, clock.clone(), punk_tui::Colors::TrueColor).unwrap();
    (Sim::new(app, clock, 70, 14), restart)
}

#[test]
fn first_run_opens_settings_and_saves() {
    let root = temp_dir("first-run");
    let settings = root.join("settings.json");
    let workspace = root.join("work");
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::write(workspace.join("a.txt"), "a").unwrap();

    let cli = CliArgs {
        settings: settings.clone(),
        workspace: Some(workspace),
        greeting: None,
        help: false,
    };

    let (mut sim, restart) = sim_for(&cli);
    let screen = sim.screen();
    assert!(
        screen.contains("First run: configure your greeting"),
        "expected first-run settings screen, got:\n{screen}"
    );
    assert!(!settings.exists(), "settings file should not exist yet");

    // Append " world" to the default "Hello" greeting and save with Enter.
    sim.keys(" world").key(KeyCode::Enter);
    assert!(
        restart.load(Ordering::SeqCst),
        "saving settings must request a restart"
    );
    assert!(settings.exists(), "saving must create the settings file");
    let (_, loaded) = load_settings(&CliArgs {
        settings: settings.clone(),
        ..CliArgs::default()
    })
    .unwrap();
    assert_eq!(loaded.greeting, "Hello world");
    assert!(!loaded.first_run);

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn cli_override_wins_over_settings_file() {
    let root = temp_dir("override");
    let settings = root.join("settings.json");
    let workspace = root.join("work");
    std::fs::create_dir_all(&workspace).unwrap();
    save_settings_atomic(
        &settings,
        &FileSettings {
            greeting: "From file".to_string(),
            workspace: workspace.clone(),
        },
    )
    .unwrap();

    let cli = CliArgs {
        settings,
        workspace: None,
        greeting: Some("From CLI".to_string()),
        help: false,
    };
    let (sim, _) = sim_for(&cli);
    let screen = sim.screen();
    assert!(
        screen.contains("(CLI override)"),
        "expected CLI override marker, got:\n{screen}"
    );
    assert!(
        screen.contains("Greeting: From CLI"),
        "expected CLI greeting to win, got:\n{screen}"
    );
    assert!(
        !screen.contains("Greeting: From file"),
        "file greeting must not override CLI flag:\n{screen}"
    );

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn saving_keeps_file_workspace_and_shows_greeting_override_note() {
    let root = temp_dir("override-save");
    let settings = root.join("settings.json");
    let ws_file = root.join("ws-file");
    let ws_cli = root.join("ws-cli");
    std::fs::create_dir_all(&ws_file).unwrap();
    std::fs::create_dir_all(&ws_cli).unwrap();
    save_settings_atomic(
        &settings,
        &FileSettings {
            greeting: "Initial".to_string(),
            workspace: ws_file.clone(),
        },
    )
    .unwrap();

    let cli = CliArgs {
        settings: settings.clone(),
        workspace: Some(ws_cli),
        greeting: Some("Hi".to_string()),
        help: false,
    };

    let (mut sim1, restart1) = sim_for(&cli);
    let main_screen = sim1.screen();
    assert!(main_screen.contains("Greeting: Hi"));
    assert!(main_screen.contains("(CLI override)"));

    sim1.key('s');
    let settings_screen = sim1.screen();
    assert!(
        settings_screen.contains("--greeting overrides the saved value for this run"),
        "expected greeting override note on settings screen, got:\n{settings_screen}"
    );

    // Clear "Initial" (7 chars) and type "Yo", then save and restart.
    for _ in 0.."Initial".len() {
        sim1.key(KeyCode::Backspace);
    }
    sim1.keys("Yo").key(KeyCode::Enter);
    assert!(
        restart1.load(Ordering::SeqCst),
        "saving settings must request a restart"
    );

    let (saved, _) = load_settings(&CliArgs {
        settings: settings.clone(),
        ..CliArgs::default()
    })
    .unwrap();
    assert_eq!(saved.greeting, "Yo");
    assert_eq!(
        saved.workspace, ws_file,
        "one-off --workspace CLI override must not be persisted into settings.json"
    );

    // Restarting with the same CLI flags still shows the CLI greeting override.
    let (sim2, _) = sim_for(&cli);
    assert!(sim2.screen().contains("Greeting: Hi"));

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn save_settings_and_restart_loads_updated_settings() {
    let root = temp_dir("restart");
    let settings = root.join("settings.json");
    let workspace = root.join("work");
    std::fs::create_dir_all(&workspace).unwrap();
    save_settings_atomic(
        &settings,
        &FileSettings {
            greeting: "Before".to_string(),
            workspace,
        },
    )
    .unwrap();

    let cli = CliArgs {
        settings,
        workspace: None,
        greeting: None,
        help: false,
    };

    // Run 1: open settings, update greeting, save & quit with restart flag set.
    let (mut sim1, restart1) = sim_for(&cli);
    assert!(sim1.screen().contains("Greeting: Before"));
    sim1.key('s').keys("!").key(KeyCode::Enter);
    assert!(
        restart1.load(Ordering::SeqCst),
        "run 1 must signal restart after saving settings"
    );

    // Run 2: reload from disk and verify the updated greeting is shown on the main screen.
    let (sim2, restart2) = sim_for(&cli);
    let screen = sim2.screen();
    assert!(
        screen.contains("Greeting: Before!"),
        "run 2 should show updated greeting, got:\n{screen}"
    );
    assert!(!restart2.load(Ordering::SeqCst));

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn disappearing_capability_returns_failed_without_hanging() {
    let root = temp_dir("disappear");
    let settings = root.join("settings.json");
    let workspace = root.join("work");
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::write(workspace.join("one.txt"), "1").unwrap();
    std::fs::write(workspace.join("two.txt"), "2").unwrap();
    save_settings_atomic(
        &settings,
        &FileSettings {
            greeting: "Hi".to_string(),
            workspace: workspace.clone(),
        },
    )
    .unwrap();

    let cli = CliArgs {
        settings,
        workspace: None,
        greeting: None,
        help: false,
    };
    let (mut sim, _) = sim_for(&cli);
    let before = sim.screen();
    assert!(
        before.contains("Ready: 2 files"),
        "expected initial workspace status, got:\n{before}"
    );

    // Remove the backing workspace directory while the app is running.
    std::fs::remove_dir_all(&workspace).unwrap();
    sim.key('r');
    let after = sim.screen();
    assert!(
        after.contains("workspace unavailable"),
        "expected Command.Error.Failed message, got:\n{after}"
    );

    // App stays responsive after the failure.
    sim.key('q');

    let _ = std::fs::remove_dir_all(&root);
}
