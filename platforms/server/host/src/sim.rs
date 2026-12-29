//! Simulations: the app's `simulations` (platforms/server/Sim.roc), run in a world the test
//! controls, with ambit's deterministic capabilities. The clock only moves when the simulation
//! says so, randomness comes from a seed, the key-value store, the database and the document
//! database can go down, and `Sim.together!` runs requests at the same time, switching between
//! them at each effect in an order the seed picks. Each simulation runs with several seeds; the
//! report names the seed of a failure, and `PUNK_SIM_SEED` runs only that one again.
//!
//! The app's `expect!` tests run in the same world, once each, with seed 1.
//!
//! An app's `server/tests/punk.rs` runs them:
//!
//! ```ignore
//! #[test]
//! fn punk() {
//!     punk_server::sim::Simulations::new()
//!         .tables(|run| testing::simulation(&format!("notes_{run}"), notes::SCHEMA))
//!         .run()
//!         .assert_passed();
//! }
//! ```
//!
//! Without the `sim` feature only the hosted functions are here, and they do nothing: a server
//! doesn't carry the simulated world.

// Without `sim` the scheduler is there for `before_effect`, but nothing starts one.
#![cfg_attr(not(feature = "sim"), allow(dead_code))]

use std::cell::RefCell;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};

use ambit_roc_abi::{RocList, RocPair, RocStr};

use crate::{DbError, OPEN, OPEN_DOCUMENTS, RocResponse};

/// The tables of a run's database, for what a test does as their owner: `Sim.migrate!` and
/// `Sim.sql!`. `punk_server_postgres::testing::simulation` gives them, with an empty schema:
/// the runner brings it to a version of the app's `schema.sql` when the test needs it.
pub trait Tables {
    /// The app's rendered manifest queries, built before the simulation starts.
    fn query_sql(&self) -> Option<Arc<crate::QuerySql>> {
        None
    }

    /// Applies the versions of the app's `schema.sql` up to `version` (all of them: `None`)
    /// that the database doesn't have yet. Gives the version the database is at now.
    fn migrate(&self, version: Option<u32>) -> Result<u32, DbError>;

    /// Runs SQL as the owner of the tables, past their policies.
    fn sql(&self, sql: &str) -> Result<(), DbError>;
}

/// `Http.Request` of `platforms/server/Http.roc`: five fields of the same alignment, in
/// alphabetical order.
#[repr(C)]
pub struct RocRequest {
    body: RocList<u8>,
    headers: RocList<RocPair>,
    method: RocStr,
    path: RocStr,
    query: RocStr,
}

// SAFETY: it holds lists and `Str`s.
unsafe impl ambit_roc_abi::Element for RocRequest {
    const REFCOUNTED: bool = true;
}

/// What `Sim.sent_to_host!` gives of each request: both fields have the same alignment, in
/// alphabetical order.
#[repr(C)]
pub struct RocSent {
    body: RocList<u8>,
    headers: RocList<RocPair>,
}

// SAFETY: it holds two lists.
unsafe impl ambit_roc_abi::Element for RocSent {
    const REFCOUNTED: bool = true;
}

// SAFETY: it holds two lists.
unsafe impl ambit_roc_abi::Element for RocResponse {
    const REFCOUNTED: bool = true;
}

// --- Switching between the requests of `Sim.together!` ------------------------------------------

/// Lets one of the requests of `Sim.together!` run at a time, and picks the next one at each
/// effect, from the seed: the same seed, the same order.
pub(crate) struct Scheduler {
    state: Mutex<Turns>,
    changed: Condvar,
}

struct Turns {
    /// Whose turn it is.
    turn: usize,
    /// Which requests have not finished.
    running: Vec<bool>,
    /// splitmix64.
    random: u64,
}

impl Turns {
    fn next_random(&mut self) -> u64 {
        self.random = self.random.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.random;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    /// Gives the turn to one of the requests still running, if any.
    fn pick(&mut self) {
        let running: Vec<usize> = (0..self.running.len())
            .filter(|&i| self.running[i])
            .collect();
        if !running.is_empty() {
            let n = running.len() as u64;
            self.turn = running[(self.next_random() % n) as usize];
        }
    }
}

impl Scheduler {
    pub(crate) fn new(requests: usize, seed: u64) -> Self {
        let mut turns = Turns {
            turn: 0,
            running: vec![true; requests],
            random: seed ^ 0x5eed_5eed_5eed_5eed,
        };
        turns.pick();
        Self {
            state: Mutex::new(turns),
            changed: Condvar::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Turns> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn wait_for_turn<'a>(&'a self, mut turns: MutexGuard<'a, Turns>, me: usize) {
        while turns.turn != me {
            turns = self
                .changed
                .wait(turns)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
    }

    /// Waits until it is this request's turn.
    pub(crate) fn start(&self, me: usize) {
        let turns = self.lock();
        self.wait_for_turn(turns, me);
    }

    /// The request is about to use an effect: the seed picks who goes on (perhaps itself).
    fn switch(&self, me: usize) {
        let mut turns = self.lock();
        turns.pick();
        self.changed.notify_all();
        self.wait_for_turn(turns, me);
    }

    /// The request has its answer: one of the others goes on.
    pub(crate) fn finish(&self, me: usize) {
        let mut turns = self.lock();
        turns.running[me] = false;
        turns.pick();
        self.changed.notify_all();
    }
}

thread_local! {
    /// The scheduler of the `Sim.together!` this thread runs a request of, and which one.
    static TURN: RefCell<Option<(Arc<Scheduler>, usize)>> = const { RefCell::new(None) };
}

/// Called before each effect of the app. In a request of `Sim.together!` another request may go
/// first; never inside a transaction, which would hold locks the others may wait for.
pub(crate) fn before_effect() {
    let turn = TURN.with(|t| t.borrow().clone());
    let Some((scheduler, me)) = turn else {
        return;
    };
    // A hosted function that works on the open transaction holds it borrowed while it calls
    // `app`: that is inside a transaction too.
    let in_transaction = OPEN.with(|o| o.try_borrow().map_or(true, |o| o.is_some()))
        || OPEN_DOCUMENTS.with(|o| o.try_borrow().map_or(true, |o| o.is_some()));
    if !in_transaction {
        scheduler.switch(me);
    }
}

pub(crate) fn set_turn(turn: Option<(Arc<Scheduler>, usize)>) {
    TURN.with(|t| *t.borrow_mut() = turn);
}

// --- Hosted functions ----------------------------------------------------------------------------

fn not_simulated() -> RocResponse {
    tracing::error!("the app used Sim outside a simulation");
    RocResponse {
        body: RocList::from_bytes(b"Sim is for simulations\n"),
        headers: RocList::empty(),
        status: 500,
    }
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_request")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_request(
    method: RocStr,
    path: RocStr,
    query: RocStr,
    headers: RocList<RocPair>,
    body: RocList<u8>,
) -> RocResponse {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    if let Some(response) = world::request(&method, &path, &query, &headers, &body) {
        return response;
    }
    let _ = (method, path, query, headers, body);
    not_simulated()
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_together")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_together(requests: RocList<RocRequest>) -> RocList<RocResponse> {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    if let Some(responses) = world::together(requests.as_slice()) {
        return responses;
    }
    RocList::from_vec(
        requests
            .as_slice()
            .iter()
            .map(|_| not_simulated())
            .collect(),
    )
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_advance")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_advance(milliseconds: i64) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::advance(milliseconds);
    let _ = milliseconds;
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_down")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_down(part: u8) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::set(part, true);
    let _ = part;
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_up")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_up(part: u8) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::set(part, false);
    let _ = part;
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_has_secret_header")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_has_secret_header(method: RocStr, url: RocStr, name: RocStr) -> u8 {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    {
        u8::from(world::has_secret_header(
            method.as_str(),
            url.as_str(),
            name.as_str(),
        ))
    }
    #[cfg(not(feature = "sim"))]
    {
        let _ = (method, url, name);
        0
    }
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_sent_to")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_sent_to(method: RocStr, url: RocStr) -> RocList<RocSent> {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    {
        RocList::from_vec(world::sent_to(method.as_str(), url.as_str()))
    }
    #[cfg(not(feature = "sim"))]
    {
        let _ = (method, url);
        RocList::empty()
    }
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_http_reply")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_http_reply(
    method: RocStr,
    url: RocStr,
    status: u16,
    headers: RocList<RocPair>,
    body: RocList<u8>,
) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::http_reply(
        method.as_str(),
        url.as_str(),
        status,
        headers.as_slice(),
        body.as_slice(),
    );
    let _ = (method, url, status, headers, body);
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_failed")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_failed(message: RocStr) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::failed(message.as_str());
    let _ = message;
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_seed")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_seed() -> u64 {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    if let Some(seed) = world::seed() {
        return seed;
    }
    0
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_migrate")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_migrate(version: i64) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::migrate(version);
    let _ = version;
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_sql")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_sql(sql: RocStr) {
    let _hosted = ambit_roc_abi::request::hosted();
    #[cfg(feature = "sim")]
    world::sql(sql.as_str());
    let _ = sql;
}

/// `Sim.signed_token!`: the arguments in Roc's order, the claims first.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_sim_signed_token")
)]
#[cfg_attr(
    not(any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    )),
    unsafe(no_mangle)
)]
pub extern "C" fn roc_sim_signed_token(claims: RocStr, key: RocStr) -> RocStr {
    let _hosted = ambit_roc_abi::request::hosted();
    RocStr::new(&signed_token(key.as_str(), claims.as_str()))
}

/// A compact JSON Web Token: the header `{"alg":"HS256","typ":"JWT"}`, these claims, and the
/// HMAC-SHA256 of both with `key` (RFC 7519), each in base64url without padding.
fn signed_token(key: &str, claims: &str) -> String {
    let input = format!(
        "{}.{}",
        base64url(br#"{"alg":"HS256","typ":"JWT"}"#),
        base64url(claims.as_bytes())
    );
    // Any key length: the app decides which it accepts. The same HMAC as
    // `Secret.signHmacSha256!`.
    let mac = crate::hmac_sha256(key.as_bytes(), input.as_bytes());
    format!("{input}.{}", base64url(&mac))
}

fn base64url(bytes: &[u8]) -> String {
    const DIGITS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = chunk.iter().fold(0u32, |n, b| (n << 8) | u32::from(*b)) << (8 * (3 - chunk.len()));
        for i in 0..=chunk.len() {
            out.push(DIGITS[(n >> (18 - 6 * i) & 63) as usize] as char);
        }
    }
    out
}

#[cfg(feature = "sim")]
pub use world::{Failure, Report, Simulations};

#[cfg(feature = "sim")]
mod world {
    use std::cell::RefCell;
    use std::rc::Rc;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, UNIX_EPOCH};

    use ambit_caps_sim::{Faults, MemKv, SeededRandom, SimClock};
    use ambit_roc_abi::{RocList, RocPair, RocStr};
    use ambit_server::http;

    use super::{RocRequest, RocSent, Scheduler, set_turn};
    use crate::documents::{Change, Doc, Documents, DocumentsTransaction, Filter, Search, Stage};
    use crate::{
        App, Database, DbError, Handler, OutboundResponse, Request, Response, RocResponse, Rows,
        Settings, SimHttpClient, Transaction, Value, to_roc_response, with_app,
    };

    unsafe extern "C" {
        /// The name and settings of each of the app's simulations: `simulations_for_host!` of
        /// platforms/server/main.roc.
        fn roc_simulations() -> RocList<RocSimulation>;

        /// Runs simulation number `index` once: `simulate_for_host!`.
        fn roc_simulate(index: u64);

        /// The name and settings of each of the app's `expect!` tests: `expects_for_host!`.
        fn roc_expects() -> RocList<RocSimulation>;

        /// Runs `expect!` test number `index`: `expect_for_host!`.
        fn roc_expect(index: u64);
    }

    /// An `expect!` test (once, seed 1) or a simulation (with each seed).
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Kind {
        Expect,
        Simulation,
    }

    /// `{ name : Str, settings : List((Str, Str)) }`: of the same alignment, in alphabetical
    /// order.
    #[repr(C)]
    struct RocSimulation {
        name: RocStr,
        settings: RocList<RocPair>,
    }

    // SAFETY: it holds a `Str` and a list.
    unsafe impl ambit_roc_abi::Element for RocSimulation {
        const REFCOUNTED: bool = true;
    }

    /// 2023-11-14 22:13:20 UTC: the time at which every run starts, as in ambit's specs.
    const START: Duration = Duration::from_secs(1_700_000_000);

    /// The world of the run on this thread.
    struct World {
        app: Rc<App>,
        clock: SimClock,
        kv: MemKv,
        database_down: Arc<AtomicBool>,
        documents_down: Arc<AtomicBool>,
        http_client: SimHttpClient,
        seed: u64,
        /// For `Sim.together!`: a new order each time, from the seed.
        together: std::cell::Cell<u64>,
        failures: RefCell<Vec<String>>,
        /// The owner of the database's tables, when the runner has one (`Simulations::tables`).
        tables: Option<Box<dyn super::Tables>>,
        /// The version of `schema.sql` the database is at: `None` until the test first needs it.
        version: std::cell::Cell<Option<u32>>,
        /// Whether that is the last version, as a request needs it.
        latest: std::cell::Cell<bool>,
    }

    thread_local! {
        static WORLD: RefCell<Option<Rc<World>>> = const { RefCell::new(None) };
    }

    fn world() -> Option<Rc<World>> {
        WORLD.with(|w| w.borrow().clone())
    }

    pub(super) fn seed() -> Option<u64> {
        world().map(|w| w.seed)
    }

    pub(super) fn failed(message: &str) {
        match world() {
            Some(w) => w.failures.borrow_mut().push(message.to_owned()),
            None => tracing::error!("Sim.equal!/check! outside a simulation: {message}"),
        }
    }

    /// Brings the tables to the last version of `schema.sql`: before each request, as the app
    /// is written for it (a test that chose an older one with `Sim.migrate!` gets the migration
    /// here), and before `Sim.sql!` when the test chose no version.
    fn ensure_tables(w: &World, for_request: bool) {
        let Some(tables) = &w.tables else { return };
        if w.latest.get() || (!for_request && w.version.get().is_some()) {
            return;
        }
        // Once is enough, also when it fails.
        w.latest.set(true);
        match tables.migrate(None) {
            Ok(version) => w.version.set(Some(version)),
            Err(e) => failed(&format!(
                "the tables could not be brought to the last version of schema.sql: {e}"
            )),
        }
    }

    pub(super) fn migrate(version: i64) {
        let Some(w) = world() else { return };
        let Some(tables) = &w.tables else {
            failed(
                "Sim.migrate! needs the owner of the tables: the runner in server/tests/ gives them with Simulations::tables",
            );
            return;
        };
        let Ok(wanted) = u32::try_from(version) else {
            failed(&format!("Sim.migrate! {version}: there is no such version"));
            return;
        };
        if let Some(now) = w.version.get()
            && wanted < now
        {
            failed(&format!(
                "Sim.migrate! {wanted}: the database is at version {now} already, and can't go back. Call Sim.migrate! before the first request: a request brings the database to the last version"
            ));
            return;
        }
        match tables.migrate(Some(wanted)) {
            Ok(now) => {
                w.version.set(Some(now));
                w.latest.set(false);
            }
            Err(e) => failed(&format!("Sim.migrate! {wanted} failed: {e}")),
        }
    }

    pub(super) fn sql(sql: &str) {
        let Some(w) = world() else { return };
        let Some(tables) = &w.tables else {
            failed(
                "Sim.sql! needs the owner of the tables: the runner in server/tests/ gives them with Simulations::tables",
            );
            return;
        };
        ensure_tables(&w, false);
        if let Err(e) = tables.sql(sql) {
            failed(&format!("Sim.sql! failed: {e}\n    {sql}"));
        }
    }

    pub(super) fn advance(milliseconds: i64) {
        if let Some(w) = world() {
            if milliseconds < 0 {
                failed("Sim.advance! can't turn the clock back");
            } else {
                w.clock.advance(Duration::from_millis(milliseconds as u64));
            }
        }
    }

    /// `Sim.down!` and `Sim.up!`. The parts are numbered as in `part_code` of Sim.roc.
    pub(super) fn set(part: u8, down: bool) {
        let Some(w) = world() else { return };
        match (part, down) {
            (0, true) => w.kv.fail(Faults::All),
            (1, true) => w.kv.fail(Faults::Writes),
            (0 | 1, false) => w.kv.fail(Faults::None),
            (2, _) => w.database_down.store(down, Ordering::SeqCst),
            (3, _) => w.documents_down.store(down, Ordering::SeqCst),
            (4, _) => w.http_client.set_down(down),
            _ => {}
        }
    }

    pub(super) fn has_secret_header(method: &str, url: &str, name: &str) -> bool {
        world().is_some_and(|w| w.http_client.has_secret_header(method, url, name))
    }

    pub(super) fn sent_to(method: &str, url: &str) -> Vec<RocSent> {
        let Some(w) = world() else { return Vec::new() };
        w.http_client
            .sent_to(method, url)
            .into_iter()
            .map(|request| RocSent {
                body: RocList::from_vec(request.body),
                headers: RocList::from_vec(
                    request
                        .headers
                        .iter()
                        .map(|(name, value)| RocPair {
                            first: RocStr::new(name),
                            second: RocStr::new(value),
                        })
                        .collect(),
                ),
            })
            .collect()
    }

    pub(super) fn http_reply(
        method: &str,
        url: &str,
        status: u16,
        headers: &[RocPair],
        body: &[u8],
    ) {
        let Some(w) = world() else { return };
        w.http_client.set_reply(
            method,
            url,
            OutboundResponse {
                status,
                headers: headers
                    .iter()
                    .map(|p| (p.first.as_str().to_owned(), p.second.as_str().to_owned()))
                    .collect(),
                body: body.to_vec(),
            },
        );
    }

    fn to_request(
        method: &str,
        path: &str,
        query: &str,
        headers: &[RocPair],
        body: &[u8],
    ) -> Request {
        let uri = if query.is_empty() {
            path.to_owned()
        } else {
            format!("{path}?{query}")
        };
        let mut builder = http::Request::builder().method(method).uri(uri);
        for pair in headers {
            builder = builder.header(pair.first.as_str(), pair.second.as_str());
        }
        builder.body(body.to_vec()).unwrap_or_else(|e| {
            failed(&format!(
                "the simulation made a request HTTP can't carry: {e}"
            ));
            http::Request::new(Vec::new())
        })
    }

    pub(super) fn request(
        method: &RocStr,
        path: &RocStr,
        query: &RocStr,
        headers: &RocList<RocPair>,
        body: &RocList<u8>,
    ) -> Option<RocResponse> {
        let w = world()?;
        ensure_tables(&w, true);
        let req = to_request(
            method.as_str(),
            path.as_str(),
            query.as_str(),
            headers.as_slice(),
            body.as_slice(),
        );
        Some(to_roc_response(w.app.handle(req)))
    }

    pub(super) fn together(requests: &[RocRequest]) -> Option<RocList<RocResponse>> {
        let w = world()?;
        ensure_tables(&w, true);
        let requests: Vec<Request> = requests
            .iter()
            .map(|r| {
                to_request(
                    r.method.as_str(),
                    r.path.as_str(),
                    r.query.as_str(),
                    r.headers.as_slice(),
                    r.body.as_slice(),
                )
            })
            .collect();
        let round = w.together.get().wrapping_add(1);
        w.together.set(round);
        let scheduler = Arc::new(Scheduler::new(
            requests.len(),
            w.seed.wrapping_mul(0x2545_f491_4f6c_dd1d) ^ round,
        ));
        let app: &App = &w.app;
        let responses: Vec<Response> = std::thread::scope(|scope| {
            let handles: Vec<_> = requests
                .into_iter()
                .enumerate()
                .map(|(me, req)| {
                    let scheduler = Arc::clone(&scheduler);
                    let app = SendApp(app);
                    scope.spawn(move || {
                        let app = app;
                        scheduler.start(me);
                        set_turn(Some((Arc::clone(&scheduler), me)));
                        let response = app.0.handle(req);
                        set_turn(None);
                        scheduler.finish(me);
                        response
                    })
                })
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().expect("a request of Sim.together! panicked"))
                .collect()
        });
        Some(RocList::from_vec(
            responses.into_iter().map(to_roc_response).collect(),
        ))
    }

    /// The app, to share with the threads of `Sim.together!`: the hosted functions only read it,
    /// and its capabilities are `Send + Sync`.
    struct SendApp<'a>(&'a App);
    // SAFETY: `App` is only read through `&self`; its fields are boxed `Send + Sync`
    // capabilities and settings.
    unsafe impl Send for SendApp<'_> {}

    // --- The database and document database, with an outage switch ----------------------------

    fn database_down() -> DbError {
        DbError::new("08006", "the database is down (Sim.down! Database)")
    }

    struct SimDatabase {
        inner: Box<dyn Database>,
        down: Arc<AtomicBool>,
    }

    impl SimDatabase {
        fn check(&self) -> Result<(), DbError> {
            if self.down.load(Ordering::SeqCst) {
                Err(database_down())
            } else {
                Ok(())
            }
        }
    }

    impl Database for SimDatabase {
        fn validate_capabilities(&self, json: &str) -> Result<(), DbError> {
            self.inner.validate_capabilities(json)
        }

        fn render_manifest_queries(&self, json: &str) -> Result<crate::QuerySql, DbError> {
            self.inner.render_manifest_queries(json)
        }

        fn run(&self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
            self.check()?;
            self.inner.run(sql, params)
        }

        fn run_as(
            &self,
            settings: &[(String, String)],
            sql: &str,
            params: &[Value],
        ) -> Result<Rows, DbError> {
            self.check()?;
            self.inner.run_as(settings, sql, params)
        }

        fn begin(&self, settings: &[(String, String)]) -> Result<Box<dyn Transaction>, DbError> {
            self.check()?;
            Ok(Box::new(SimTransaction {
                inner: self.inner.begin(settings)?,
                down: Arc::clone(&self.down),
            }))
        }
    }

    struct SimTransaction {
        inner: Box<dyn Transaction>,
        down: Arc<AtomicBool>,
    }

    impl Transaction for SimTransaction {
        fn run(&mut self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
            if self.down.load(Ordering::SeqCst) {
                return Err(database_down());
            }
            self.inner.run(sql, params)
        }

        fn commit(self: Box<Self>) -> Result<(), DbError> {
            if self.down.load(Ordering::SeqCst) {
                // Dropping the inner transaction rolls it back.
                return Err(database_down());
            }
            self.inner.commit()
        }
    }

    fn documents_down() -> DbError {
        DbError::new("6", "the document database is down (Sim.down! Documents)")
    }

    struct SimDocuments<D: ?Sized> {
        inner: Box<D>,
        down: Arc<AtomicBool>,
    }

    impl<D: Documents + ?Sized> SimDocuments<D> {
        fn check(&self) -> Result<(), DbError> {
            if self.down.load(Ordering::SeqCst) {
                Err(documents_down())
            } else {
                Ok(())
            }
        }
    }

    impl<D: Documents + ?Sized> Documents for SimDocuments<D> {
        fn find(&self, collection: &str, search: &Search) -> Result<Vec<Doc>, DbError> {
            self.check()?;
            self.inner.find(collection, search)
        }
        fn count(&self, collection: &str, search: &Search) -> Result<u64, DbError> {
            self.check()?;
            self.inner.count(collection, search)
        }
        fn insert(&self, collection: &str, document: &Doc) -> Result<(), DbError> {
            self.check()?;
            self.inner.insert(collection, document)
        }
        fn update(
            &self,
            collection: &str,
            filter: &Filter,
            changes: &[Change],
        ) -> Result<u64, DbError> {
            self.check()?;
            self.inner.update(collection, filter, changes)
        }
        fn delete(&self, collection: &str, filter: &Filter) -> Result<u64, DbError> {
            self.check()?;
            self.inner.delete(collection, filter)
        }
        fn aggregate(
            &self,
            collection: &str,
            search: &Search,
            stages: &[Stage],
        ) -> Result<Vec<Doc>, DbError> {
            self.check()?;
            self.inner.aggregate(collection, search, stages)
        }
        fn aggregate_count(
            &self,
            collection: &str,
            search: &Search,
            stages: &[Stage],
        ) -> Result<u64, DbError> {
            self.check()?;
            self.inner.aggregate_count(collection, search, stages)
        }
        fn begin(&self) -> Result<Box<dyn DocumentsTransaction>, DbError> {
            self.check()?;
            Ok(Box::new(SimDocuments {
                inner: self.inner.begin()?,
                down: Arc::clone(&self.down),
            }))
        }
    }

    impl DocumentsTransaction for SimDocuments<dyn DocumentsTransaction> {
        fn commit(self: Box<Self>) -> Result<(), DbError> {
            if self.down.load(Ordering::SeqCst) {
                let _ = self.inner.rollback();
                return Err(documents_down());
            }
            self.inner.commit()
        }
        fn rollback(self: Box<Self>) -> Result<(), DbError> {
            self.inner.rollback()
        }
    }

    // --- The runner ------------------------------------------------------------------------------

    /// Gives a run its own database: the name is unique per simulation and seed (`s2_seed7`),
    /// for a schema of its own. `None` skips the simulations (no test database here).
    type MakeDatabase = Box<dyn Fn(&str) -> Option<Box<dyn Database>>>;
    type MakeTables = Box<dyn Fn(&str) -> Option<(Box<dyn super::Tables>, Box<dyn Database>)>>;
    type MakeDocuments = Box<dyn Fn(&str) -> Option<Box<dyn Documents>>>;

    /// The app's `expect!` tests and simulations, and how to run them.
    pub struct Simulations {
        seeds: Vec<u64>,
        only: Option<String>,
        database: Option<MakeDatabase>,
        tables: Option<MakeTables>,
        documents: Option<MakeDocuments>,
    }

    impl Default for Simulations {
        fn default() -> Self {
            Self::new()
        }
    }

    impl Simulations {
        /// Each `expect!` test runs once, with seed 1. Each simulation runs with the seeds 1 to
        /// 20, or `PUNK_SIM_SEEDS` of them, or only `PUNK_SIM_SEED` (to run a failure again).
        /// `PUNK_ONLY` runs only the tests and simulations whose name has that text in it.
        /// Without [`Simulations::tables`] or [`Simulations::database`] every query fails with
        /// "08000", as in a server given no database.
        pub fn new() -> Self {
            let seeds = match (
                std::env::var("PUNK_SIM_SEED")
                    .ok()
                    .and_then(|s| s.parse().ok()),
                std::env::var("PUNK_SIM_SEEDS")
                    .ok()
                    .and_then(|s| s.parse().ok()),
            ) {
                (Some(seed), _) => vec![seed],
                (None, Some(n)) => (1..=n).collect(),
                (None, None) => (1..=20).collect(),
            };
            Self {
                seeds,
                only: std::env::var("PUNK_ONLY").ok().filter(|s| !s.is_empty()),
                database: None,
                tables: None,
                documents: None,
            }
        }

        /// Runs each simulation with these seeds.
        pub fn seeds(mut self, seeds: impl IntoIterator<Item = u64>) -> Self {
            self.seeds = seeds.into_iter().collect();
            self
        }

        /// A new database for each run, from its name: for Postgres, a schema of its own with the
        /// app's tables (`punk_server_postgres::testing::database`).
        pub fn database<D: Database>(mut self, make: impl Fn(&str) -> Option<D> + 'static) -> Self {
            self.database = Some(Box::new(move |name| {
                make(name).map(|d| Box::new(d) as Box<dyn Database>)
            }));
            self
        }

        /// A new database for each run, from its name, with the owner of its tables: for
        /// Postgres, `punk_server_postgres::testing::simulation`, an empty schema of its own. The
        /// tables come when the run first needs them, at the last version of `schema.sql` or the
        /// one `Sim.migrate!` asks for; `Sim.sql!` works on them as their owner.
        pub fn tables<T: super::Tables + 'static, D: Database>(
            mut self,
            make: impl Fn(&str) -> Option<(T, D)> + 'static,
        ) -> Self {
            self.tables = Some(Box::new(move |name| {
                make(name).map(|(t, d)| {
                    (
                        Box::new(t) as Box<dyn super::Tables>,
                        Box::new(d) as Box<dyn Database>,
                    )
                })
            }));
            self
        }

        /// A new document database for each run, from its name.
        pub fn documents<D: Documents>(
            mut self,
            make: impl Fn(&str) -> Option<D> + 'static,
        ) -> Self {
            self.documents = Some(Box::new(move |name| {
                make(name).map(|d| Box::new(d) as Box<dyn Documents>)
            }));
            self
        }

        /// Runs every `expect!` test once, and then every simulation with every seed, one after
        /// the other, on this thread.
        pub fn run(self) -> Report {
            let mut report = Report::default();
            let wanted = |name: &str| self.only.as_deref().is_none_or(|only| name.contains(only));
            for (index, (name, settings)) in list(Kind::Expect).iter().enumerate() {
                if !wanted(name) {
                    continue;
                }
                let run_name = format!("e{index}");
                match self.run_one(Kind::Expect, index, settings, 1, &run_name) {
                    Outcome::Passed => report.passed += 1,
                    Outcome::Skipped(why) => {
                        report.skipped.push(format!("expect! \"{name}\": {why}"))
                    }
                    Outcome::Failed(problems) => report.failures.push(Failure {
                        kind: Kind::Expect,
                        simulation: name.clone(),
                        seed: 1,
                        problems,
                    }),
                }
            }
            for (index, (name, settings)) in list(Kind::Simulation).iter().enumerate() {
                if !wanted(name) {
                    continue;
                }
                for &seed in &self.seeds {
                    let run_name = format!("s{index}_seed{seed}");
                    let outcome = self.run_one(Kind::Simulation, index, settings, seed, &run_name);
                    match outcome {
                        Outcome::Passed => report.passed += 1,
                        Outcome::Skipped(why) => {
                            report.skipped.push(format!("{name}: {why}"));
                            break;
                        }
                        Outcome::Failed(problems) => {
                            report.failures.push(Failure {
                                kind: Kind::Simulation,
                                simulation: name.clone(),
                                seed,
                                problems,
                            });
                            // One seed that fails is enough to go on with.
                            break;
                        }
                    }
                }
            }
            report
        }

        fn run_one(
            &self,
            kind: Kind,
            index: usize,
            settings: &Settings,
            seed: u64,
            run_name: &str,
        ) -> Outcome {
            let clock = SimClock::at(UNIX_EPOCH + START);
            let kv = MemKv::new();
            let database_down = Arc::new(AtomicBool::new(false));
            let documents_down = Arc::new(AtomicBool::new(false));
            let http_client = SimHttpClient::new();
            let app = match App::new(
                clock.clone(),
                SeededRandom::new(seed),
                kv.clone(),
                settings.clone(),
            ) {
                Ok(app) => app
                    .without_default_request_timeout()
                    .with_http_client(http_client.clone()),
                Err(bad) => return Outcome::Failed(bad.problems),
            };
            let mut tables = None;
            let app = match (&self.tables, &self.database) {
                (Some(make), _) => match make(run_name) {
                    None => return Outcome::Skipped("no test database".into()),
                    Some((owner, inner)) => {
                        tables = Some(owner);
                        app.with_database(SimDatabase {
                            inner,
                            down: Arc::clone(&database_down),
                        })
                    }
                },
                (None, Some(make)) => match make(run_name) {
                    None => return Outcome::Skipped("no test database".into()),
                    Some(inner) => app.with_database(SimDatabase {
                        inner,
                        down: Arc::clone(&database_down),
                    }),
                },
                (None, None) => Ok(app),
            };
            let app = match app {
                Ok(mut app) => {
                    if let Some(sql) = tables.as_ref().and_then(|owner| owner.query_sql()) {
                        app.query_sql = sql;
                    }
                    app
                }
                Err(bad) => return Outcome::Failed(bad.problems),
            };
            let app = match &self.documents {
                None => app,
                Some(make) => match make(run_name) {
                    None => return Outcome::Skipped("no test document database".into()),
                    Some(inner) => app.with_documents(SimDocuments {
                        inner,
                        down: Arc::clone(&documents_down),
                    }),
                },
            };
            let world = Rc::new(World {
                app: Rc::new(app),
                clock,
                kv,
                database_down,
                documents_down,
                http_client,
                seed,
                together: std::cell::Cell::new(0),
                failures: RefCell::new(Vec::new()),
                tables,
                version: std::cell::Cell::new(None),
                latest: std::cell::Cell::new(false),
            });
            WORLD.with(|w| *w.borrow_mut() = Some(Rc::clone(&world)));
            // SAFETY: the app's `simulate_for_host!` and `expect_for_host!` take an index; the
            // hosted functions they call find the app set by `with_app` and the world set above.
            with_app(&world.app, || match kind {
                Kind::Expect => unsafe { roc_expect(index as u64) },
                Kind::Simulation => unsafe { roc_simulate(index as u64) },
            });
            WORLD.with(|w| *w.borrow_mut() = None);
            let failures = world.failures.take();
            if failures.is_empty() {
                Outcome::Passed
            } else {
                Outcome::Failed(failures)
            }
        }
    }

    enum Outcome {
        Passed,
        Skipped(String),
        Failed(Vec<String>),
    }

    /// The names and settings of the app's `expect!` tests or simulations. The app's settings
    /// check is not run here: there is no app yet.
    fn list(kind: Kind) -> Vec<(String, Settings)> {
        // SAFETY: `expects_for_host!` and `simulations_for_host!` take nothing, call no hosted
        // function and return a list we own.
        let list = match kind {
            Kind::Expect => unsafe { roc_expects() },
            Kind::Simulation => unsafe { roc_simulations() },
        };
        list.as_slice()
            .iter()
            .map(|s| {
                let settings = s
                    .settings
                    .as_slice()
                    .iter()
                    .fold(Settings::new(), |settings, pair| {
                        settings.set(pair.first.as_str(), pair.second.as_str())
                    });
                (s.name.as_str().to_owned(), settings)
            })
            .collect()
    }

    /// What the `expect!` tests and simulations found.
    #[derive(Debug, Default)]
    pub struct Report {
        /// Runs (an `expect!` test, or a simulation with one seed) that passed.
        pub passed: usize,
        /// Tests and simulations that didn't run, and why.
        pub skipped: Vec<String>,
        pub failures: Vec<Failure>,
    }

    /// An `expect!` test that failed, or a simulation with the first seed it failed with.
    #[derive(Debug)]
    pub struct Failure {
        pub kind: Kind,
        /// The name of the test or simulation.
        pub simulation: String,
        pub seed: u64,
        pub problems: Vec<String>,
    }

    impl Report {
        /// Panics with every failure, each with the seed that runs it again.
        pub fn assert_passed(&self) {
            for skipped in &self.skipped {
                eprintln!("skipped {skipped}");
            }
            if self.failures.is_empty() {
                return;
            }
            let mut text = String::new();
            for f in &self.failures {
                text.push_str(&match f.kind {
                    Kind::Expect => format!("\nexpect! \"{}\" failed:\n", f.simulation),
                    Kind::Simulation => format!(
                        "\nsimulation \"{}\" failed with seed {} (PUNK_SIM_SEED={} runs only that seed):\n",
                        f.simulation, f.seed, f.seed
                    ),
                });
                for p in &f.problems {
                    text.push_str(&format!("  - {p}\n"));
                }
            }
            panic!(
                "{} of the tests in punk failed (PUNK_ONLY=<part of a name> runs only those):{text}",
                self.failures.len()
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{base64url, signed_token};

    #[test]
    fn base64url_has_no_padding() {
        assert_eq!(base64url(b""), "");
        assert_eq!(base64url(b"f"), "Zg");
        assert_eq!(base64url(b"fo"), "Zm8");
        assert_eq!(base64url(b"foo"), "Zm9v");
        assert_eq!(base64url(&[0xfb, 0xff]), "-_8");
    }

    #[test]
    fn a_signed_token_verifies_with_its_key() {
        let key = "a test key of at least thirty-two bytes, never a real one";
        let token = signed_token(key, r#"{"sub":"ada"}"#);
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts[0], "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9");
        assert_eq!(parts[1], base64url(br#"{"sub":"ada"}"#));
        let input = format!("{}.{}", parts[0], parts[1]);
        let mac = signed_token(key, r#"{"sub":"ada"}"#);
        assert_eq!(token, mac, "the same claims and key, the same token");
        use hmac::{Hmac, KeyInit, Mac};
        let mut check = <Hmac<sha2::Sha256> as KeyInit>::new_from_slice(key.as_bytes()).unwrap();
        check.update(input.as_bytes());
        assert_eq!(parts[2], base64url(&check.finalize().into_bytes()));
        assert_ne!(token, signed_token("another key", r#"{"sub":"ada"}"#));
    }
}
