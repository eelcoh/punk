//! Embedding layer for `embed-demo`: parses CLI flags, loads and saves settings, implements
//! `embed_ui::Commands`, and runs the restart loop around `embed_ui::init`.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use ambit_caps::Clock;
use embed_ui::{Commands, WithCommands};
use punk_tui::Cancel;

/// Parsed command-line options. CLI overrides win over values read from the settings file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CliArgs {
    pub settings: PathBuf,
    pub workspace: Option<PathBuf>,
    pub greeting: Option<String>,
    /// Test hook: panic inside `workspace.status` to verify terminal restoration on panic.
    pub panic_on_status: bool,
    pub help: bool,
}

impl Default for CliArgs {
    fn default() -> Self {
        Self {
            settings: PathBuf::from("settings.json"),
            workspace: None,
            greeting: None,
            panic_on_status: false,
            help: false,
        }
    }
}

/// Parses CLI flags from an iterator of OS arguments (without the program name).
pub fn parse_args(args: impl IntoIterator<Item = OsString>) -> Result<CliArgs, String> {
    let mut parsed = CliArgs::default();
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        let Some(flag) = arg.to_str() else {
            return Err(format!("invalid UTF-8 argument: {}", arg.to_string_lossy()));
        };
        match flag {
            "--settings" => {
                let value = iter
                    .next()
                    .ok_or_else(|| "missing path after --settings".to_string())?;
                parsed.settings = PathBuf::from(value);
            }
            "--workspace" => {
                let value = iter
                    .next()
                    .ok_or_else(|| "missing path after --workspace".to_string())?;
                parsed.workspace = Some(PathBuf::from(value));
            }
            "--greeting" => {
                let value = iter
                    .next()
                    .ok_or_else(|| "missing text after --greeting".to_string())?;
                let text = value
                    .into_string()
                    .map_err(|_| "--greeting must be valid UTF-8".to_string())?;
                parsed.greeting = Some(text);
            }
            "--panic-on-status" => parsed.panic_on_status = true,
            "-h" | "--help" => parsed.help = true,
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(parsed)
}

/// Persisted settings stored as JSON at `CliArgs::settings`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileSettings {
    pub greeting: String,
    pub workspace: PathBuf,
}

/// Effective settings for one run of the embedded TUI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EffectiveSettings {
    pub greeting: String,
    pub workspace: PathBuf,
    pub first_run: bool,
    pub cli_override: bool,
}

/// Reads settings from `cli.settings` (marking `first_run = true` when missing) and applies CLI
/// overrides so flags always win over the file.
pub fn load_settings(cli: &CliArgs) -> Result<EffectiveSettings, String> {
    let (base, first_run) = match std::fs::read_to_string(&cli.settings) {
        Ok(raw) => {
            let value: serde_json::Value = serde_json::from_str(&raw)
                .map_err(|e| format!("{}: {e}", cli.settings.display()))?;
            let greeting = value["greeting"]
                .as_str()
                .ok_or_else(|| {
                    format!(
                        "{}: missing string field `greeting`",
                        cli.settings.display()
                    )
                })?
                .to_string();
            let workspace = value["workspace"].as_str().ok_or_else(|| {
                format!(
                    "{}: missing string field `workspace`",
                    cli.settings.display()
                )
            })?;
            (
                FileSettings {
                    greeting,
                    workspace: PathBuf::from(workspace),
                },
                false,
            )
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (
            FileSettings {
                greeting: "Hello".to_string(),
                workspace: cli.workspace.clone().unwrap_or_else(|| PathBuf::from(".")),
            },
            true,
        ),
        Err(e) => return Err(format!("{}: {e}", cli.settings.display())),
    };

    let cli_override = cli.greeting.is_some() || cli.workspace.is_some();
    Ok(EffectiveSettings {
        greeting: cli.greeting.clone().unwrap_or(base.greeting),
        workspace: cli.workspace.clone().unwrap_or(base.workspace),
        first_run,
        cli_override,
    })
}

/// Saves settings atomically via a `.part` file and rename so a crash or cancel cannot truncate
/// the settings file.
pub fn save_settings_atomic(path: &Path, settings: &FileSettings) -> Result<(), String> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
    }
    let body = serde_json::json!({
        "greeting": settings.greeting,
        "workspace": settings.workspace.to_string_lossy(),
    })
    .to_string();
    let part = path.with_extension("json.part");
    let written = std::fs::write(&part, body).and_then(|_| std::fs::rename(&part, path));
    written.map_err(|e| {
        let _ = std::fs::remove_file(&part);
        format!("{}: {e}", path.display())
    })
}

/// Host command implementation handed to `embed_ui::init(...).with_commands(...)`.
#[derive(Clone)]
pub struct HostState {
    settings_path: PathBuf,
    effective: EffectiveSettings,
    restart: Arc<AtomicBool>,
    panic_on_status: bool,
}

impl HostState {
    pub fn new(
        settings_path: PathBuf,
        effective: EffectiveSettings,
        restart: Arc<AtomicBool>,
        panic_on_status: bool,
    ) -> Self {
        Self {
            settings_path,
            effective,
            restart,
            panic_on_status,
        }
    }
}

impl Commands for HostState {
    fn settings_read(&self, _: &str, _: &Cancel) -> Result<String, String> {
        Ok(serde_json::json!({
            "greeting": self.effective.greeting,
            "workspace": self.effective.workspace.to_string_lossy(),
            "firstRun": self.effective.first_run,
            "cliOverride": self.effective.cli_override,
        })
        .to_string())
    }

    fn settings_save(&self, arg: &str, _: &Cancel) -> Result<String, String> {
        let value: serde_json::Value =
            serde_json::from_str(arg).map_err(|e| format!("invalid settings JSON: {e}"))?;
        let greeting = value["greeting"]
            .as_str()
            .ok_or_else(|| "missing string field `greeting`".to_string())?
            .to_string();
        let workspace = value["workspace"]
            .as_str()
            .ok_or_else(|| "missing string field `workspace`".to_string())?;
        save_settings_atomic(
            &self.settings_path,
            &FileSettings {
                greeting,
                workspace: PathBuf::from(workspace),
            },
        )?;
        self.restart.store(true, Ordering::SeqCst);
        Ok("{\"saved\":true}".to_string())
    }

    fn workspace_status(&self, _: &str, _: &Cancel) -> Result<String, String> {
        if self.panic_on_status {
            panic!("simulated handler panic");
        }
        let entries = std::fs::read_dir(&self.effective.workspace).map_err(|e| {
            format!(
                "workspace unavailable ({}): {e}",
                self.effective.workspace.display()
            )
        })?;
        let mut files = 0usize;
        for entry in entries {
            let entry = entry.map_err(|e| format!("workspace read failed: {e}"))?;
            if entry
                .metadata()
                .map_err(|e| format!("workspace stat failed: {e}"))?
                .is_file()
            {
                files += 1;
            }
        }
        Ok(serde_json::json!({ "files": files }).to_string())
    }
}

/// Builds one instance of the embedded app wired with fresh settings and a restart flag.
pub fn build_app(
    cli: &CliArgs,
    clock: impl Clock,
    colors: punk_tui::Colors,
) -> Result<(punk_tui::App, Arc<AtomicBool>), String> {
    let effective = load_settings(cli)?;
    let restart = Arc::new(AtomicBool::new(false));
    let host = HostState::new(
        cli.settings.clone(),
        effective,
        Arc::clone(&restart),
        cli.panic_on_status,
    );
    let app = embed_ui::init(clock)
        .with_colors(colors)
        .with_commands(host);
    Ok((app, restart))
}

/// Runs the embedded app in a restart loop without needing any new quit API: when `settings.save`
/// succeeds, it sets the host's `restart` flag before returning `Cmd::Quit`, and this loop reloads
/// settings and starts the app again.
pub fn run_session<C: Clock>(
    cli: &CliArgs,
    mut make_clock: impl FnMut() -> C,
    colors: punk_tui::Colors,
    mut runner: impl FnMut(punk_tui::App) -> std::io::Result<()>,
) -> Result<usize, String> {
    let mut runs = 0usize;
    loop {
        let (app, restart) = build_app(cli, make_clock(), colors)?;
        runner(app).map_err(|e| format!("terminal error: {e}"))?;
        runs += 1;
        if !restart.load(Ordering::SeqCst) {
            return Ok(runs);
        }
    }
}
