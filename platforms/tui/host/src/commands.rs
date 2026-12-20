//! Host commands (ADR 0028): the work of the program that embeds the app, which the app asks
//! for with `Command.run` and `Command.start`. The embedding program implements [`Handlers`]
//! (punk generates a typed `Commands` trait from `punk.toml` that does it) and gives it to the
//! app with [`crate::App::with_handlers`]; the generated `with_commands` does both.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// At most this many bytes in a reply or a progress message: a text in a frame (ADR 0027).
pub const MAX_REPLY: usize = 64 * 1024;

/// How a command runs, from `punk.toml`: whether it is a job (`progress = true`) and whether
/// it runs on the serial queue, one at a time (`serial = true`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Kind {
    pub progress: bool,
    pub serial: bool,
}

/// What a handler of a plain command sees of the app: whether the run was cancelled (the app
/// quit). It can't send progress.
#[derive(Debug, Clone, Default)]
pub struct Cancel(Arc<AtomicBool>);

impl Cancel {
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether to stop: the app cancelled the job, started another under its key, or quit.
    /// Check it between items; a handler can't be stopped in the middle of one.
    pub fn cancelled(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }

    pub(crate) fn set(&self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// What a handler of a job (`progress = true`) sees of the app: it reports progress and checks
/// whether it was cancelled.
pub struct Job<'a> {
    cancel: &'a Cancel,
    progress: &'a dyn Fn(String),
}

impl<'a> Job<'a> {
    /// A job for a handler: `progress` gets each progress message. For tests of a handler in
    /// plain Rust; the platform makes its own.
    pub fn new(cancel: &'a Cancel, progress: &'a dyn Fn(String)) -> Self {
        Self { cancel, progress }
    }

    /// A progress message (JSON text for the app's progress decoder). The app sees only the
    /// newest one when it is busy. A message larger than 64 KiB is dropped.
    pub fn progress(&self, json: impl Into<String>) {
        let json = json.into();
        if json.len() > MAX_REPLY {
            tracing::warn!(
                bytes = json.len(),
                "a progress message larger than 64 KiB was dropped"
            );
            return;
        }
        (self.progress)(json);
    }

    /// See [`Cancel::cancelled`].
    pub fn cancelled(&self) -> bool {
        self.cancel.cancelled()
    }
}

/// The host commands of an app, as the platform calls them: by name, with the JSON the app's
/// encoder wrote, giving the JSON for the app's decoder or why the command failed.
///
/// A handler runs on a worker thread. A handler that panics ends the app (the hosts build with
/// `panic = "abort"`): return `Err` for a failure the app should handle.
pub trait Handlers: Send + Sync + 'static {
    /// How the command `name` runs; `None` for a name the wiring doesn't know.
    fn kind(&self, name: &str) -> Option<Kind>;

    /// Runs the plain command `name`.
    fn run(&self, name: &str, arg: &str, cancel: &Cancel) -> Result<String, String>;

    /// Runs the job `name`.
    fn run_job(&self, name: &str, arg: &str, job: &Job) -> Result<String, String>;
}

/// The handlers of an app without host commands: it knows none.
pub struct NoCommands;

impl Handlers for NoCommands {
    fn kind(&self, _: &str) -> Option<Kind> {
        None
    }

    fn run(&self, name: &str, _: &str, _: &Cancel) -> Result<String, String> {
        Err(unknown(name))
    }

    fn run_job(&self, name: &str, _: &str, _: &Job) -> Result<String, String> {
        Err(unknown(name))
    }
}

pub(crate) fn unknown(name: &str) -> String {
    format!("the program has no command \"{name}\"")
}

/// A run the app still waits for: its cancel flag, and the newest progress message it hasn't
/// seen yet (progress is coalesced: a worker only tells the app when the slot was empty).
#[derive(Clone, Default)]
pub(crate) struct Run {
    pub cancel: Cancel,
    pub progress: Arc<Mutex<Option<String>>>,
}

/// A reply checked against [`MAX_REPLY`].
pub(crate) fn bounded(result: Result<String, String>) -> Result<String, String> {
    match result {
        Ok(text) if text.len() > MAX_REPLY => Err("the reply is larger than 64 KiB".to_string()),
        Err(text) if text.len() > MAX_REPLY => {
            Err("the reason the command failed is larger than 64 KiB".to_string())
        }
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_are_bounded() {
        assert_eq!(
            bounded(Ok("x".repeat(MAX_REPLY))).map(|t| t.len()),
            Ok(MAX_REPLY)
        );
        assert_eq!(
            bounded(Ok("x".repeat(MAX_REPLY + 1))),
            Err("the reply is larger than 64 KiB".to_string())
        );
    }

    #[test]
    fn a_job_drops_big_progress_and_sees_its_cancel() {
        let seen = Mutex::new(Vec::new());
        let send = |text: String| seen.lock().unwrap().push(text.len());
        let cancel = Cancel::new();
        let job = Job::new(&cancel, &send);
        job.progress("x".repeat(10));
        job.progress("x".repeat(MAX_REPLY + 1));
        assert!(!job.cancelled());
        cancel.set();
        assert!(job.cancelled());
        assert_eq!(*seen.lock().unwrap(), vec![10]);
    }
}
