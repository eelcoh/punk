//! Host of punk's `tui` platform.
//!
//! roc compiles a punk terminal app to an archive (`libapp.a`) that does no I/O itself. [`App`]
//! is an ambit tui [`ambit_tui::App`]: ambit's platform owns the terminal, the event loop and
//! the worker threads, and calls `update` for every event and `view` to redraw. `App` hands each
//! event to the punk app (`roc_tui_update`), keeps the model the app gives back (a `Box` the host
//! never looks into), draws the view the app describes, and does the work the app's commands
//! ask for, off the screen's thread, with the capabilities the wiring handed to [`App::new`]:
//! the app's folder and the clock. It also runs the timers of the app's subscriptions
//! (`Clock.every`) and tells the app when one goes off (`roc_tui_tick`). The punk app itself
//! runs only on the screen's thread.
//!
//! The crate of an app links its archive next to this library and decides, in its wiring, which
//! folder the app gets and which backend runs it: ambit's native terminal in its `main`, the
//! deterministic `ambit-tui-sim` in its tests.

use std::collections::{BTreeMap, HashMap};
use std::ffi::c_void;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use ambit_caps::Clock;
use ambit_caps_dir::{Dir, DirError, DirErrorKind, RelPath};
use ambit_roc_abi::{RocList, RocStr, sanitize_log};
pub use ambit_roc_abi::{live_bytes, thread_live_bytes};
use ambit_tui::{Buffer, Cmd, Event, Key, KeyCode, Rect};

mod colors;
pub mod commands;
pub mod frame;
pub mod links;
mod render;
mod zone;
pub use colors::Colors;
pub use commands::{Cancel, Handlers, Job, NoCommands};
pub use frame::Frame;
pub use links::Links;
pub use zone::Zone;

use frame::{FocusKey, Index, Kind, RocAttr, RocNode, tag};
use render::Focus;

/// What every entry point of `platforms/tui/main.roc` gives back (`Step`): the work to do, the
/// app's new state, the screen as a frame, and whether a key was used. Roc orders fields by
/// alignment class (8-byte numbers, then pointers such as `Str`, `List` and `Box`, then bytes),
/// and within a class alphabetically.
#[repr(C)]
struct RocStep {
    frame: u64,
    version: u64,
    attrs: RocList<RocAttr>,
    cmds: RocList<RocHostCmd>,
    nodes: RocList<RocNode>,
    state: *mut c_void,
    subs: RocStr,
    used: bool,
}

/// What the app tells the host to do (`Cmd.Host`): `kind` 0 runs the command `name` with
/// `arg` under `id` (a job when `key` isn't empty), 1 stops the run `id`, 2 quits, 3 focuses
/// the element `arg`, 4 takes the focus away.
#[repr(C)]
struct RocHostCmd {
    id: u64,
    arg: RocStr,
    key: RocStr,
    name: RocStr,
    kind: u8,
}

// SAFETY: it holds `Str`s, which hold references.
unsafe impl ambit_roc_abi::Element for RocHostCmd {
    const REFCOUNTED: bool = true;
}

/// The phases of an answer, as `Cmd.roc` numbers them.
const PHASE_PROGRESS: u8 = 0;
const PHASE_DONE: u8 = 1;
const PHASE_FAILED: u8 = 2;

unsafe extern "C" {
    fn roc_tui_init() -> RocStep;
    fn roc_tui_update(
        state: *mut c_void,
        kind: u8,
        text: RocStr,
        code: u32,
        mods: u8,
        width: u16,
        height: u16,
        frame: u64,
        keys: RocList<Index>,
        focus_takes: bool,
    ) -> RocStep;
    fn roc_tui_event(
        state: *mut c_void,
        frame: u64,
        handler: u64,
        text: RocStr,
        checked: bool,
    ) -> RocStep;
    fn roc_tui_reply(state: *mut c_void, id: u64, phase: u8, text: RocStr) -> RocStep;
    fn roc_tui_tick(state: *mut c_void, ms: i64, now: i64) -> RocStep;
}

/// What comes back to the screen's thread for the app: the answer to a piece of work it asked
/// for, or a timer of its subscriptions going off.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    /// The result of the work `id`, or why it failed.
    Work {
        id: u64,
        result: Result<String, String>,
    },
    /// The work `id` has a progress message the app hasn't seen yet.
    Progress { id: u64 },
    /// The timer of `ms` milliseconds; `run` tells it from an earlier timer of the same length
    /// that the app stopped listening to.
    Tick { ms: i64, run: u64 },
}

/// A folder for an app that reads no files: every `File.read` and `File.list` fails.
pub struct NoFolder;

impl Dir for NoFolder {
    fn metadata(&self, _: &RelPath) -> Result<ambit_caps_dir::Meta, DirError> {
        Err(no_folder())
    }

    fn open(&self, _: &RelPath) -> Result<Box<dyn ambit_caps_dir::File>, DirError> {
        Err(no_folder())
    }

    fn list(&self, _: &RelPath) -> Result<Vec<ambit_caps_dir::Entry>, DirError> {
        Err(no_folder())
    }
}

fn no_folder() -> DirError {
    DirError::new(DirErrorKind::Denied, "this app was given no folder")
}

/// A punk terminal app with its capabilities.
pub struct App {
    folder: Arc<dyn Dir>,
    clock: Arc<dyn Clock>,
    /// The app's state, owned here between calls. Null only before `start`.
    state: *mut c_void,
    frame: Frame,
    /// The element with focus in `frame`, its text cursor, and how to find it again.
    focus: Focus,
    focus_key: Option<FocusKey>,
    /// Saved focus for each open focusable `inFront` scope, bottom to top.
    focus_scopes: Vec<(FocusKey, Option<FocusKey>)>,
    /// Cached active focusable `inFront` wrapper and its focusables, refreshed in `refocus`.
    active_scope: Option<usize>,
    scope_focusables: Vec<usize>,
    /// Scroll offsets of `scrollbarY` elements between frames.
    scroll: std::cell::RefCell<punk_ui_layout::Scroll>,
    /// The timers of the app's subscriptions that run now: their length, and which run it is.
    timers: BTreeMap<i64, u64>,
    runs: u64,
    /// How many colours the terminal shows.
    colors: Colors,
    /// The embedding program's host commands (ADR 0028).
    handlers: Arc<dyn Handlers>,
    /// The work the app still waits for, by id.
    work: HashMap<u64, commands::Run>,
    /// Where the elements with an `Element.id` were at the last draw.
    rects: std::cell::RefCell<HashMap<String, punk_ui_layout::Rect>>,
    /// The zone `Time.here` answers with, as text (UTC unless the program gives one).
    zone: Arc<str>,
    /// Where links may go, and the program's callback that gets a followed link's URL.
    links: Option<(Links, Follow)>,
}

/// The program's callback for a followed link (`App::on_link`).
type Follow = Arc<dyn Fn(&str) + Send + Sync>;

impl App {
    /// The app, with everything it may use: `folder` is what `File.read` and `File.list` see,
    /// `clock` what `Clock.now` and `Cmd.after` count with.
    pub fn new(folder: impl Dir, clock: impl Clock) -> Self {
        Self {
            folder: Arc::new(folder),
            clock: Arc::new(clock),
            state: std::ptr::null_mut(),
            frame: Frame::default(),
            focus: Focus::default(),
            focus_key: None,
            focus_scopes: Vec::new(),
            active_scope: None,
            scope_focusables: Vec::new(),
            scroll: std::cell::RefCell::new(punk_ui_layout::Scroll::new()),
            timers: BTreeMap::new(),
            runs: 0,
            colors: Colors::TrueColor,
            rects: std::cell::RefCell::new(HashMap::new()),
            handlers: Arc::new(NoCommands),
            work: HashMap::new(),
            zone: Arc::from(Zone::utc().to_text()),
            links: None,
        }
    }

    /// What Enter or Space on an `Element.link` does (ADR 0027, amendment "links and images"):
    /// `follow` gets the link's URL when `links` (an app's `LINKS`, from `[capabilities.links]`
    /// in its `punk.toml`) allows it: an `https://` URL of an allowed origin, or `mailto:` with
    /// `mailto = true`. The program opens it as it sees fit, in a browser or a mail program.
    /// Without this, or for any other URL, a link does nothing.
    #[must_use]
    pub fn on_link(mut self, links: Links, follow: impl Fn(&str) + Send + Sync + 'static) -> Self {
        self.links = Some((links, Arc::new(follow)));
        self
    }

    /// The app in this zone (`Zone::from_tzif` of `/etc/localtime`), for `Time.here`; UTC by
    /// default.
    #[must_use]
    pub fn with_zone(mut self, zone: &Zone) -> Self {
        self.zone = Arc::from(zone.to_text());
        self
    }

    /// The app with the embedding program's host commands (ADR 0028), by name. An app's host
    /// crate doesn't call this itself: `punk build` generates a typed `Commands` trait from
    /// `punk.toml`, and its `with_commands` turns an implementation into [`Handlers`].
    #[must_use]
    pub fn with_handlers(mut self, handlers: impl Handlers) -> Self {
        self.handlers = Arc::new(handlers);
        self
    }

    /// The app on a terminal with these colours (`Colors::detect_env` or `Colors::detect`);
    /// truecolor by default.
    #[must_use]
    pub fn with_colors(mut self, colors: Colors) -> Self {
        self.colors = colors;
        self
    }

    /// The screen as the app last described it.
    pub fn frame(&self) -> &Frame {
        &self.frame
    }

    /// Where the element with this `Element.id` was at the last draw, in cells: `(x, y, width,
    /// height)`. For tests: the conformance suite (test/ui) checks the layout with it.
    pub fn rect_of(&self, id: &str) -> Option<(i32, i32, i32, i32)> {
        self.rects.borrow().get(id).map(|r| (r.x, r.y, r.w, r.h))
    }

    /// The `id` (or else the place in the tree) of the element with focus.
    pub fn focused(&self) -> Option<&FocusKey> {
        self.focus_key.as_ref()
    }

    fn take(&mut self) -> *mut c_void {
        let state = std::mem::replace(&mut self.state, std::ptr::null_mut());
        assert!(!state.is_null(), "the tui host called the app before start");
        state
    }

    fn step(&mut self, step: RocStep) -> Cmd<Reply> {
        self.state = step.state;
        let old = std::mem::take(&mut self.frame);
        self.frame = Frame::read(step.frame, step.version, &step.nodes, &step.attrs);
        self.refocus(&old);
        let mut cmds: Vec<Cmd<Reply>> = step
            .cmds
            .as_slice()
            .iter()
            .map(|c| self.command(c))
            .collect();
        cmds.extend(self.subscribe(step.subs.as_str()));
        Cmd::Batch(cmds)
    }

    /// The timers the app listens to now (`Sub.to_host`: one length per line): the new ones
    /// start, and the ones it no longer listens to stop (their ticks are ignored).
    fn subscribe(&mut self, subs: &str) -> Vec<Cmd<Reply>> {
        let wanted: Vec<i64> = subs
            .lines()
            .filter_map(|line| line.parse::<i64>().ok())
            .filter(|ms| *ms > 0)
            .collect();
        self.timers.retain(|ms, _| wanted.contains(ms));
        let mut started = Vec::new();
        for ms in wanted {
            if !self.timers.contains_key(&ms) {
                self.runs += 1;
                self.timers.insert(ms, self.runs);
                started.push(timer(ms, self.runs));
            }
        }
        started
    }

    fn now_ms(&self) -> i64 {
        match self.clock.now().duration_since(UNIX_EPOCH) {
            Ok(since) => since.as_millis() as i64,
            Err(before) => -(before.duration().as_millis() as i64),
        }
    }

    /// One thing the app asks for (`Cmd.Host`).
    fn command(&mut self, cmd: &RocHostCmd) -> Cmd<Reply> {
        match cmd.kind {
            0 => self.work(
                cmd.id,
                cmd.name.as_str(),
                cmd.arg.as_str(),
                !cmd.key.as_str().is_empty(),
            ),
            1 => {
                // The app has given up on this run: its handler sees the flag at its next check,
                // and whatever it still sends is dropped.
                if let Some(run) = self.work.remove(&cmd.id) {
                    run.cancel.set();
                }
                Cmd::None
            }
            2 => {
                // Quit doesn't wait for handlers: they are told to stop, and cut off.
                for run in self.work.values() {
                    run.cancel.set();
                }
                Cmd::Quit
            }
            3 => {
                let key = FocusKey::Id(cmd.arg.as_str().to_string());
                if let Some(at) = self.frame.find_in_scope(&key, self.active_scope) {
                    self.set_focus(Some(at));
                }
                Cmd::None
            }
            4 => {
                self.set_focus(None);
                Cmd::None
            }
            other => {
                tracing::error!(
                    kind = other,
                    "the app asked for something the host doesn't know"
                );
                Cmd::None
            }
        }
    }

    /// The work `name` with `arg`, answered under `id`: one of the platform's own (`:read`,
    /// `:list`, `:now`, `:after`), or a host command of the embedding program.
    fn work(&mut self, id: u64, name: &str, arg: &str, job: bool) -> Cmd<Reply> {
        let arg = arg.to_string();
        let done = move |result: Result<String, String>| Reply::Work {
            id,
            result: commands::bounded(result),
        };
        match name {
            ":after" => {
                let ms = arg.parse::<u64>().unwrap_or(0);
                return Cmd::After(Duration::from_millis(ms), done(Ok(String::new())));
            }
            ":now" => {
                let clock = self.clock.clone();
                return Cmd::task(move || {
                    let ms = match clock.now().duration_since(UNIX_EPOCH) {
                        Ok(since) => since.as_millis() as i64,
                        Err(before) => -(before.duration().as_millis() as i64),
                    };
                    done(Ok(ms.to_string()))
                });
            }
            ":zone" => {
                let zone = self.zone.clone();
                return Cmd::task(move || done(Ok(zone.to_string())));
            }
            ":read" => {
                let folder = self.folder.clone();
                return Cmd::task(move || done(read(&*folder, &arg)));
            }
            ":list" => {
                let folder = self.folder.clone();
                return Cmd::task(move || done(list(&*folder, &arg)));
            }
            _ => {}
        }
        let name = name.to_string();
        let Some(kind) = self.handlers.kind(&name) else {
            let why = commands::unknown(&name);
            return Cmd::task(move || done(Err(why)));
        };
        if kind.progress != job {
            // punk check keeps `Command.job` and `progress = true` together; a wiring that
            // disagrees with the app is refused rather than guessed at.
            let why = if job {
                format!("the program's command \"{name}\" is not a job")
            } else {
                format!("the program's command \"{name}\" is a job: start it with Command.start")
            };
            return Cmd::task(move || done(Err(why)));
        }
        let run = commands::Run::default();
        self.work.insert(id, run.clone());
        let handlers = self.handlers.clone();
        let work = move |progress: &ambit_tui::Progress<Reply>| {
            // A queued serial run that was cancelled or superseded before its turn never starts.
            if run.cancel.cancelled() {
                return done(Err("cancelled".to_string()));
            }
            let result = if job {
                let slot = run.progress.clone();
                let send = move |text: String| {
                    let mut newest = slot.lock().unwrap_or_else(|e| e.into_inner());
                    if newest.replace(text).is_none() {
                        progress.send(Reply::Progress { id });
                    }
                };
                handlers.run_job(&name, &arg, &Job::new(&run.cancel, &send))
            } else {
                handlers.run(&name, &arg, &run.cancel)
            };
            done(result)
        };
        if kind.serial {
            Cmd::serial_with_progress(work)
        } else {
            Cmd::task_with_progress(work)
        }
    }
}

impl ambit_tui::App for App {
    type Msg = Reply;

    fn start(&mut self) -> Cmd<Reply> {
        // SAFETY: the app's entry point takes nothing and gives a step, which we own.
        let step = unsafe { roc_tui_init() };
        self.step(step)
    }

    fn update(&mut self, event: Event<Reply>) -> Cmd<Reply> {
        let event = match event {
            Event::Key(key) => return self.on_key(key),
            Event::Paste(text) => match self.paste(&text) {
                Some(cmd) => return cmd,
                None => Event::Paste(text),
            },
            other => other,
        };
        let event_tick = match &event {
            Event::Msg(Reply::Tick { ms, run }) => Some((*ms, *run)),
            _ => None,
        };
        // A timer the app stopped listening to: nothing reaches the app.
        if let Some((ms, run)) = event_tick
            && self.timers.get(&ms) != Some(&run)
        {
            return Cmd::None;
        }
        // The newest progress of a run the app still waits for; nothing reaches the app for a
        // run it gave up on.
        let mut progress = None;
        match &event {
            Event::Msg(Reply::Progress { id }) => {
                let newest = self.work.get(id).and_then(|run| {
                    run.progress
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .take()
                });
                match newest {
                    Some(text) => progress = Some(text),
                    None => return Cmd::None,
                }
            }
            Event::Msg(Reply::Work { id, .. }) => {
                if let Some(run) = self.work.remove(id) {
                    // Progress still in the slot came before the result: the app gets it first.
                    let newest = run
                        .progress
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .take();
                    if let Some(text) = newest {
                        let state = self.take();
                        // SAFETY: as below.
                        let step = unsafe {
                            roc_tui_reply(state, *id, PHASE_PROGRESS, RocStr::new(&text))
                        };
                        let first = self.step(step);
                        self.work.insert(*id, commands::Run::default());
                        let rest = self.update(event);
                        return Cmd::Batch(vec![first, rest]);
                    }
                }
            }
            _ => {}
        }
        let now = self.now_ms();
        let state = self.take();
        // SAFETY: `state` is the box the app gave back last, which the app takes back here (it
        // owns it from now on, with the other arguments), and it gives a new step, which we own.
        let step = unsafe {
            match event {
                Event::Key(_) => unreachable!("keys are handled by on_key"),
                Event::Paste(text) => roc_tui_update(
                    state,
                    1,
                    RocStr::new(&text),
                    0,
                    0,
                    0,
                    0,
                    0,
                    RocList::empty(),
                    false,
                ),
                Event::Resize(width, height) => roc_tui_update(
                    state,
                    2,
                    RocStr::empty(),
                    0,
                    0,
                    width,
                    height,
                    0,
                    RocList::empty(),
                    false,
                ),
                Event::Msg(Reply::Work { id, result }) => {
                    let (phase, text) = match result {
                        Ok(text) => (PHASE_DONE, text),
                        Err(text) => (PHASE_FAILED, text),
                    };
                    roc_tui_reply(state, id, phase, RocStr::new(&text))
                }
                Event::Msg(Reply::Progress { id }) => {
                    let text = progress.unwrap_or_default();
                    roc_tui_reply(state, id, PHASE_PROGRESS, RocStr::new(&text))
                }
                Event::Msg(Reply::Tick { ms, .. }) => roc_tui_tick(state, ms, now),
            }
        };
        let cmd = self.step(step);
        // A timer that still runs goes off again.
        match event_tick {
            Some((ms, run)) if self.timers.get(&ms) == Some(&run) => {
                Cmd::Batch(vec![cmd, timer(ms, run)])
            }
            _ => cmd,
        }
    }

    fn view(&self, area: Rect, buf: &mut Buffer) {
        *self.rects.borrow_mut() = render::draw(
            &self.frame,
            self.focus,
            area,
            buf,
            &mut self.scroll.borrow_mut(),
        );
        self.colors.apply(area, buf);
    }
}

// --- Focus and keys (ADR 0027) ------------------------------------------------------------------

impl App {
    /// A key: first the focused input (text editing; Enter or Space on a button; Space on a
    /// checkbox; the arrows and Space in a radio group), then the `Events.onKey` handlers of the focused element and its ancestors up to
    /// the active `inFront` scope, then the app's `Sub.onKey`. Tab and BackTab move focus inside
    /// the active scope unless a handler uses them.
    fn on_key(&mut self, key: Key) -> Cmd<Reply> {
        let scope = self.active_scope;
        let focused_in_scope = self
            .focus
            .node
            .filter(|&at| scope.is_none_or(|s| self.frame.subtree_contains(s, at)));
        if let Some(at) = focused_in_scope
            && let Some(cmd) = self.input_key(at, key)
        {
            return cmd;
        }
        let keys: Vec<Index> = match focused_in_scope {
            Some(at) => self
                .frame
                .ancestry_in_scope(at, scope)
                .into_iter()
                .filter_map(|i| self.frame.nodes[i].handler(tag::ON_KEY))
                .map(Index)
                .collect(),
            None => Vec::new(),
        };
        let tab = matches!(key.code, KeyCode::Tab | KeyCode::BackTab);
        let focus_takes = tab && !self.scope_focusables.is_empty();
        let (text, code, mods) = key_to_host(key);
        let number = self.frame.number;
        let state = self.take();
        // SAFETY: as in `update`: the app takes back its box and the arguments, and gives a step.
        let step = unsafe {
            roc_tui_update(
                state,
                0,
                RocStr::new(&text),
                code,
                mods,
                0,
                0,
                number,
                RocList::from_vec(keys),
                focus_takes,
            )
        };
        let used = step.used;
        let cmd = self.step(step);
        if !used && focus_takes {
            let more = self.move_focus(key.code == KeyCode::Tab);
            return Cmd::Batch(vec![cmd, more]);
        }
        cmd
    }

    /// What the focused element itself does with a key, if anything.
    fn input_key(&mut self, at: usize, key: Key) -> Option<Cmd<Reply>> {
        let node = self.frame.nodes.get(at)?;
        let plain = !key.mods.ctrl && !key.mods.alt;
        let press = plain && matches!(key.code, KeyCode::Enter | KeyCode::Char(' '));
        match node.kind {
            Kind::TextInput => {
                if !plain {
                    return None;
                }
                let multiline = node.attr(tag::INPUT).is_some_and(|a| a.a == 1);
                let (text, cursor) = edit(&node.text, self.focus.cursor, key.code, multiline)?;
                // A text input holds at most what a frame may carry.
                if text.len() > frame::MAX_TEXT {
                    return Some(Cmd::None);
                }
                self.focus.cursor = cursor;
                if text == node.text {
                    return Some(Cmd::None);
                }
                let handler = node.handler(tag::ON_CHANGE)?;
                Some(self.event(handler, &text, false))
            }
            Kind::Link if press => {
                let url = node.attr(tag::URL).map_or("", |a| a.text.as_str());
                match &self.links {
                    Some((links, follow)) => match links.check(url) {
                        Some(checked) => follow(&checked),
                        None => {
                            tracing::warn!(url = %url.chars().take(200).collect::<String>(), "a link punk.toml doesn't allow, so it does nothing")
                        }
                    },
                    None => tracing::debug!("a link, and the program gives no on_link"),
                }
                Some(Cmd::None)
            }
            Kind::RadioGroup if plain => {
                let count = node.options().len();
                let at = self.focus.cursor.min(count.checked_sub(1)?);
                let to = match key.code {
                    KeyCode::Char(' ') => at,
                    KeyCode::Down | KeyCode::Right => (at + 1) % count,
                    KeyCode::Up | KeyCode::Left => (at + count - 1) % count,
                    _ => return None,
                };
                let option = &self.frame.nodes[node.options()[to]];
                let chosen = option.attr(tag::CHECKED).is_some_and(|a| a.a == 1);
                let handler = option.handler(tag::ON_SELECT)?;
                self.focus.cursor = to;
                // What is chosen already is no news for the app.
                Some(if chosen {
                    Cmd::None
                } else {
                    self.event(handler, "", false)
                })
            }
            // Enter is not a key of a radio group.
            Kind::RadioGroup => None,
            Kind::Checkbox if plain && key.code == KeyCode::Char(' ') => {
                let checked = node.attr(tag::CHECKED).is_some_and(|a| a.a == 1);
                let handler = node.handler(tag::ON_TOGGLE)?;
                Some(self.event(handler, "", !checked))
            }
            _ if press => {
                let handler = node.handler(tag::ON_CLICK)?;
                Some(self.event(handler, "", false))
            }
            _ => None,
        }
    }

    /// A paste into the focused text input, if there is one inside the active scope.
    fn paste(&mut self, pasted: &str) -> Option<Cmd<Reply>> {
        let at = self.focus.node?;
        if let Some(scope) = self.active_scope
            && !self.frame.subtree_contains(scope, at)
        {
            return None;
        }
        let node = self.frame.nodes.get(at)?;
        if node.kind != Kind::TextInput {
            return None;
        }
        // Several lines keep their line breaks (`\r\n` and `\r` as `\n`).
        let multiline = node.attr(tag::INPUT).is_some_and(|a| a.a == 1);
        let pasted: String = pasted
            .replace("\r\n", "\n")
            .chars()
            .map(|c| match c {
                '\r' | '\n' if multiline => '\n',
                c if c.is_control() => ' ',
                c => c,
            })
            .collect();
        let mut chars: Vec<char> = node.text.chars().collect();
        let cursor = self.focus.cursor.min(chars.len());
        // Only as much as keeps the text within what a frame may carry.
        let mut room = frame::MAX_TEXT.saturating_sub(node.text.len());
        let added: Vec<char> = pasted
            .chars()
            .take_while(|c| {
                let fits = c.len_utf8() <= room;
                room = room.saturating_sub(c.len_utf8());
                fits
            })
            .collect();
        chars.splice(cursor..cursor, added.iter().copied());
        self.focus.cursor = cursor + added.len();
        let handler = node.handler(tag::ON_CHANGE)?;
        let text: String = chars.into_iter().collect();
        Some(self.event(handler, &text, false))
    }

    /// The handler `handler` of the frame on the screen, with its payload.
    fn event(&mut self, handler: u64, text: &str, checked: bool) -> Cmd<Reply> {
        let number = self.frame.number;
        let state = self.take();
        // SAFETY: as in `update`.
        let step = unsafe { roc_tui_event(state, number, handler, RocStr::new(text), checked) };
        self.step(step)
    }

    /// Tab (forward) or BackTab: the next focusable element inside the active scope, round the end.
    fn move_focus(&mut self, forward: bool) -> Cmd<Reply> {
        let scope = self.active_scope;
        let all = &self.scope_focusables;
        if all.is_empty() {
            return Cmd::None;
        }
        let place = self
            .focus
            .node
            .and_then(|at| all.iter().position(|&i| i == at));
        let next = match (place, forward) {
            (None, true) => 0,
            (None, false) => all.len() - 1,
            (Some(p), true) => (p + 1) % all.len(),
            (Some(p), false) => (p + all.len() - 1) % all.len(),
        };
        let target = self.frame.key(all[next]);
        let mut cmds = Vec::new();
        if let Some(at) = self.focus.node
            && scope.is_none_or(|s| self.frame.subtree_contains(s, at))
            && let Some(h) = self.frame.nodes[at].handler(tag::ON_LOSE_FOCUS)
        {
            cmds.push(self.event(h, "", false));
        }
        // `self.event` runs `step` -> `refocus`, refreshing `self.active_scope`.
        if let Some(at) = self.frame.find_in_scope(&target, self.active_scope) {
            self.set_focus(Some(at));
            if let Some(h) = self.frame.nodes[at].handler(tag::ON_FOCUS) {
                cmds.push(self.event(h, "", false));
            }
        }
        Cmd::Batch(cmds)
    }

    fn set_focus(&mut self, at: Option<usize>) {
        self.focus = Focus {
            node: at,
            cursor: at.map_or(0, |i| start(&self.frame.nodes[i])),
        };
        self.focus_key = at.map(|i| self.frame.key(i));
    }

    /// After a new frame: keep the `inFront` focus-scope stack in sync with the frame's
    /// focusable `inFront` wrappers, moving focus into newly opened scopes and restoring saved
    /// focus when scopes close. Within the active scope, find focus again by id or path; if gone,
    /// move to the nearest preceding focusable element inside the scope.
    fn refocus(&mut self, old: &Frame) {
        if self.frame.error.is_some() {
            self.focus.node = None;
            self.active_scope = None;
            self.scope_focusables.clear();
            return;
        }
        let scope_nodes = self.frame.in_front_scopes();
        let active_scope = scope_nodes.last().copied();
        self.active_scope = active_scope;
        self.scope_focusables = self.frame.scope_focusables(active_scope);
        let new_keys: Vec<FocusKey> = scope_nodes
            .iter()
            .take(frame::MAX_DEPTH)
            .map(|&s| self.frame.scope_key(s))
            .collect();
        let old_top = self.focus_scopes.last().map(|(k, _)| k.clone());
        let common = self
            .focus_scopes
            .iter()
            .zip(new_keys.iter())
            .take_while(|((old_k, _), new_k)| old_k == *new_k)
            .count();
        let popped = self.focus_scopes.len() > common;
        let lowest_popped_saved = popped.then(|| self.focus_scopes[common].1.clone());
        let prev_focus = self.focus_key.clone();
        self.focus_scopes.truncate(common);
        let pushed = new_keys.len() > common;
        for (i, key) in new_keys.into_iter().skip(common).enumerate() {
            if self.focus_scopes.len() >= frame::MAX_DEPTH {
                break;
            }
            let saved = if i == 0 {
                lowest_popped_saved
                    .clone()
                    .unwrap_or_else(|| prev_focus.clone())
            } else {
                None
            };
            self.focus_scopes.push((key, saved));
        }
        let new_top = self.focus_scopes.last().map(|(k, _)| k.clone());

        if pushed && new_top != old_top {
            let first = self.scope_focusables.first().copied();
            self.set_focus(first);
            return;
        }
        if popped && !pushed {
            match lowest_popped_saved.flatten() {
                Some(key) => self.restore_focus_in_scope(old, &key, active_scope, true),
                None => self.set_focus(None),
            }
            return;
        }
        let Some(key) = self.focus_key.clone() else {
            self.focus.node = None;
            return;
        };
        self.restore_focus_in_scope(old, &key, active_scope, false);
    }

    fn restore_focus_in_scope(
        &mut self,
        old: &Frame,
        key: &FocusKey,
        scope: Option<usize>,
        reset_cursor: bool,
    ) {
        if let Some(at) = self.frame.find_in_scope(key, scope) {
            let node = &self.frame.nodes[at];
            let keeps = match node.kind {
                // The option with the focus may be gone.
                Kind::RadioGroup => self.focus.cursor < node.options().len(),
                _ => self.focus.cursor <= node.text.chars().count(),
            };
            self.focus.node = Some(at);
            if reset_cursor || !keeps {
                self.focus.cursor = start(node);
            }
            self.focus_key = Some(self.frame.key(at));
            return;
        }
        let before = old
            .find(key)
            .map_or(0, |at| old.focusables().iter().filter(|&&i| i < at).count());
        let all = &self.scope_focusables;
        let at = match before {
            0 => all.first().copied(),
            n => all.get(n - 1).or(all.last()).copied(),
        };
        self.set_focus(at);
    }
}

/// Where the cursor is in an element that gets the focus: after a text, and in a radio group on
/// the option Tab enters it at.
fn start(node: &frame::Node) -> usize {
    match node.kind {
        Kind::RadioGroup => node.entry(),
        _ => node.text.chars().count(),
    }
}

/// A key on a text input: the new text and cursor, or `None` for a key it doesn't use.
/// With several lines, Enter starts a new line, Up and Down move between lines (and
/// go on to the app on the first and the last), and Home and End stay on the line.
fn edit(text: &str, cursor: usize, code: KeyCode, multiline: bool) -> Option<(String, usize)> {
    let mut chars: Vec<char> = text.chars().collect();
    let cursor = cursor.min(chars.len());
    // The start of the line the cursor is on, and its end.
    let start = chars[..cursor]
        .iter()
        .rposition(|&c| c == '\n')
        .map_or(0, |i| i + 1);
    let end = chars[cursor..]
        .iter()
        .position(|&c| c == '\n')
        .map_or(chars.len(), |i| cursor + i);
    let cursor = match code {
        KeyCode::Enter if multiline => {
            chars.insert(cursor, '\n');
            cursor + 1
        }
        KeyCode::Up if multiline && start > 0 => {
            let above = chars[..start - 1]
                .iter()
                .rposition(|&c| c == '\n')
                .map_or(0, |i| i + 1);
            (above + (cursor - start)).min(start - 1)
        }
        KeyCode::Down if multiline && end < chars.len() => {
            let below = end + 1;
            let below_end = chars[below..]
                .iter()
                .position(|&c| c == '\n')
                .map_or(chars.len(), |i| below + i);
            (below + (cursor - start)).min(below_end)
        }
        KeyCode::Home if multiline => start,
        KeyCode::End if multiline => end,
        KeyCode::Char(c) if !c.is_control() => {
            chars.insert(cursor, c);
            cursor + 1
        }
        KeyCode::Backspace if cursor > 0 => {
            chars.remove(cursor - 1);
            cursor - 1
        }
        KeyCode::Backspace => 0,
        KeyCode::Delete => {
            if cursor < chars.len() {
                chars.remove(cursor);
            }
            cursor
        }
        KeyCode::Left => cursor.saturating_sub(1),
        KeyCode::Right => (cursor + 1).min(chars.len()),
        KeyCode::Home => 0,
        KeyCode::End => chars.len(),
        _ => return None,
    };
    Some((chars.into_iter().collect(), cursor))
}

/// The timer of a subscription: `ms` from now, the app hears of it.
fn timer(ms: i64, run: u64) -> Cmd<Reply> {
    Cmd::After(Duration::from_millis(ms as u64), Reply::Tick { ms, run })
}

/// A key as `Tui.key_from_host` reads it: the character, the key's code and the modifiers.
fn key_to_host(key: Key) -> (String, u32, u8) {
    let mods = if key.mods.ctrl {
        1
    } else if key.mods.alt {
        2
    } else {
        0
    };
    let code = match key.code {
        KeyCode::Char(c) => return (c.to_string(), 0, mods),
        KeyCode::Enter => 1,
        KeyCode::Esc => 2,
        KeyCode::Backspace => 3,
        KeyCode::Delete => 4,
        KeyCode::Tab => 5,
        KeyCode::BackTab => 6,
        KeyCode::Up => 7,
        KeyCode::Down => 8,
        KeyCode::Left => 9,
        KeyCode::Right => 10,
        KeyCode::Home => 11,
        KeyCode::End => 12,
        KeyCode::PageUp => 13,
        KeyCode::PageDown => 14,
        KeyCode::Insert => 15,
        KeyCode::F(n) => 100 + u32::from(n),
    };
    (String::new(), code, mods)
}

fn path(arg: &str) -> Result<RelPath, String> {
    if arg.is_empty() {
        Ok(RelPath::root())
    } else {
        RelPath::parse(arg).map_err(|e| e.message)
    }
}

fn read(folder: &dyn Dir, arg: &str) -> Result<String, String> {
    use std::io::Read;
    let mut file = folder.open(&path(arg)?).map_err(|e| e.message)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).map_err(|e| e.to_string())?;
    String::from_utf8(bytes).map_err(|_| format!("{arg} is not UTF-8 text"))
}

fn list(folder: &dyn Dir, arg: &str) -> Result<String, String> {
    let mut names: Vec<String> = folder
        .list(&path(arg)?)
        .map_err(|e| e.message)?
        .into_iter()
        .map(|e| {
            if e.is_dir {
                format!("{}/", e.name)
            } else {
                e.name
            }
        })
        .collect();
    names.sort();
    Ok(names.join("\n"))
}

// --- The runtime: memory and crashes ------------------------------------------------------------

#[unsafe(no_mangle)]
pub extern "C" fn roc_alloc(length: usize, alignment: usize) -> *mut u8 {
    ambit_roc_abi::allocate(length, alignment)
}

/// # Safety
/// `ptr` came from `roc_alloc` or `roc_realloc` with this alignment.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn roc_dealloc(ptr: *mut u8, alignment: usize) {
    // SAFETY: by the caller's promise.
    unsafe { ambit_roc_abi::deallocate(ptr, alignment) }
}

/// # Safety
/// `ptr` came from `roc_alloc` or `roc_realloc` with this alignment.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn roc_realloc(ptr: *mut u8, new_length: usize, alignment: usize) -> *mut u8 {
    // SAFETY: by the caller's promise.
    unsafe { ambit_roc_abi::reallocate(ptr, new_length, alignment) }
}

/// # Safety
/// `bytes` points at `len` bytes.
unsafe fn text<'a>(bytes: *const u8, len: usize) -> std::borrow::Cow<'a, str> {
    // SAFETY: by the caller's promise.
    String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(bytes, len) })
}

/// # Safety
/// `bytes` points at `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn roc_dbg(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    let message = unsafe { text(bytes, len) };
    tracing::debug!("dbg: {}", sanitize_log(&message));
}

/// # Safety
/// `bytes` points at `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn roc_expect_failed(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    let message = unsafe { text(bytes, len) };
    tracing::error!("expect failed: {}", sanitize_log(message.trim()));
}

/// A crash can't unwind through the app, and the app's memory is in an unknown state, so the
/// program stops. punk rules out `crash` outside tests (P101), so this is a bug in the app or
/// the compiler.
///
/// # Safety
/// `bytes` points at `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn roc_crashed(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    let message = unsafe { text(bytes, len) };
    let message = sanitize_log(&message);
    tracing::error!("the app crashed: {message}");
    eprintln!("Roc crashed: {message}");
    std::process::abort();
}
