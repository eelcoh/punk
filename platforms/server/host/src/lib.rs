//! Host of punk's `server` platform.
//!
//! roc compiles a punk server app to an archive (`libapp.a`) that does no I/O itself: for each
//! request ambit's server platform calls [`App::handle`], which calls the app's `roc_handle`
//! with Roc's C ABI. The app reaches the world only through the functions exported here
//! (`roc_kv_get`, `roc_clock_now`, ...), and those only through the capabilities the wiring
//! handed to [`App::new`]: the app's signature is everything it can do, as in ambit.
//!
//! The crate of an app links its archive next to this library and decides, in its wiring, which
//! capabilities the app gets: the real ones in its `main`, the deterministic ones of
//! `ambit-server-sim` in its tests.

use std::cell::{Cell, RefCell};
use std::sync::Arc;
use std::time::{Duration, Instant, UNIX_EPOCH};

pub mod capabilities;
mod database;
pub mod health;
#[cfg(any(target_os = "hermit", test))]
pub mod hermit_secrets;
#[cfg(any(feature = "logging", test))]
pub mod logging;
pub mod microvm;
pub mod pool_metrics;
pub mod shutdown;
#[cfg(any(feature = "otel", test))]
pub mod telemetry;
pub mod telemetry_config;
pub use database::{
    Database, DbError, QuerySql, Rows, Transaction, Value, is_decimal, parse_uuid, uuid_text,
};
pub mod documents;
pub mod http_client;
pub mod sim;
pub use documents::{
    Accumulator, Change, Comparison, Doc, Documents, DocumentsTransaction, Filter, Order, Search,
    Stage,
};
pub use http_client::{
    HttpClient, HttpError, NoHttpClient, Origin, OutboundRequest, OutboundResponse, ParsedUrl,
    Scheme, SimHttpClient, parse_origin, parse_url,
};

use ambit_caps::{Clock, Kv, Random};
use ambit_roc_abi::request::Trap;
use ambit_roc_abi::{Element, RocList, RocPair, RocStr, RocTry, sanitize_log};
pub use ambit_roc_abi::{live_bytes, thread_live_bytes};
use ambit_server::http::{HeaderName, HeaderValue, StatusCode, header};
pub use ambit_server::{Handler, Request, Response};
use http_client::SecretHeader;

/// Default incoming request timeout when `[limits] request-timeout` is not declared (ADR 0010).
pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// The monotonic deadline of the incoming request running on this thread, if any (ADR 0010).
pub fn request_deadline() -> Option<Instant> {
    ambit_roc_abi::request::deadline()
}

/// Time remaining until the incoming request's deadline, if any (zero once elapsed).
pub fn remaining_timeout() -> Option<Duration> {
    ambit_roc_abi::request::remaining()
}

/// Runs `f` with a thread-local incoming request deadline (`Instant::now() + timeout`) active.
/// Intended for tests of backend crates (`punk-server-postgres`, `punk-server-mongo`,
/// `punk-server-http`) that read [`request_deadline`] / [`remaining_timeout`].
pub fn with_request_deadline<R>(timeout: Duration, f: impl FnOnce() -> R) -> R {
    ambit_roc_abi::request::with_deadline(timeout, Instant::now() + timeout, f)
}

/// Marks the active request on this thread as timed out (ADR 0010). Capability crates call this
/// when an operation was cancelled specifically because of the request deadline (for instance,
/// Postgres `SET LOCAL statement_timeout` or an outbound HTTP deadline whose timer fired a
/// fraction of a millisecond before `Instant::now()` crossed the host's deadline).
pub fn mark_request_timeout() {
    ambit_roc_abi::request::mark_timeout();
}

// One authoritative list of every host C ABI symbol callable by a compiled Roc server app:
// runtime hooks (alloc/dealloc/realloc/dbg/expect_failed/crashed), server effects, and sim
// effects. On Linux x86-64/AArch64 each symbol is exported as a tiny assembly shim that disarms
// guard-page stack recovery before any stack access in host code and tail-jumps to
// `__ambit_roc_host_<symbol>` (ADR 0011).
ambit_roc_abi::host_entry_shims!(
    HOST_ENTRY_SYMBOLS,
    register_host_shims,
    punk_server_shims_start,
    punk_server_shims_end,
    [
        roc_alloc,
        roc_dealloc,
        roc_realloc,
        roc_dbg,
        roc_expect_failed,
        roc_crashed,
        roc_clock_now,
        roc_random_u64,
        roc_secret_verify_hmac_sha256,
        roc_secret_sign_hmac_sha256,
        roc_config_settings,
        roc_kv_get,
        roc_kv_put,
        roc_kv_delete,
        roc_log_info,
        roc_log_warn,
        roc_log_error,
        roc_http_send,
        roc_http_send_with_secrets,
        roc_pg_run,
        roc_pg_begin,
        roc_pg_commit,
        roc_pg_rollback,
        roc_mongo_begin,
        roc_mongo_commit,
        roc_mongo_rollback,
        roc_mongo_run,
        roc_sim_request,
        roc_sim_together,
        roc_sim_advance,
        roc_sim_down,
        roc_sim_up,
        roc_sim_http_reply,
        roc_sim_has_secret_header,
        roc_sim_sent_to,
        roc_sim_failed,
        roc_sim_seed,
        roc_sim_migrate,
        roc_sim_sql,
        roc_sim_signed_token,
    ]
);

/// Preallocates per-worker 2 MiB owned request stacks with guards and installs the stack-fault
/// handler (ADR 0011): on Linux alternate signal stacks and a `SIGSEGV` handler, on Hermit x86-64
/// the patched kernel's guarded stacks and `#PF` hook. Call once at startup before `serve`;
/// no-op elsewhere.
pub fn install_request_stacks(threads: usize) -> Result<(), String> {
    register_host_shims();
    ambit_roc_abi::request::install_request_stacks(threads)
}

/// Every host C ABI symbol exported behind an entry shim on Linux.
pub fn host_entry_symbols() -> &'static [&'static str] {
    HOST_ENTRY_SYMBOLS
}

/// The app's result: `Http.Response` of `platforms/server/Http.roc`. Fields of the same alignment
/// are in alphabetical order, the `U16` comes last.
#[repr(C)]
pub struct RocResponse {
    body: RocList<u8>,
    headers: RocList<RocPair>,
    status: u16,
}

/// `Kv.get_host!`: `{ code : U8, text : Str }`, the `Str` first.
#[repr(C)]
pub struct RocFound {
    text: RocStr,
    code: u8,
}

/// `Sql.Param` and `Row.Cell`: `{ kind : U8, text : Str }`, the `Str` first.
#[repr(C)]
pub struct RocCell {
    text: RocStr,
    kind: u8,
}

// SAFETY: it holds a `Str`.
unsafe impl ambit_roc_abi::Element for RocCell {
    const REFCOUNTED: bool = true;
}

/// What `Postgres.run_host!` gives: the fields of the same alignment in alphabetical order, the
/// `Bool` last.
#[repr(C)]
pub struct RocRun {
    affected: u64,
    columns: RocList<RocStr>,
    error_code: RocStr,
    error_message: RocStr,
    rows: RocList<RocList<RocCell>>,
    ok: bool,
}

/// `Bson.Node`: `{ kind : U8, name : Str, size : U64, text : Str }`. Roc puts the `U64` before
/// the `Str`s (of the same alignment, plain values come first) and the `U8` last.
#[repr(C)]
pub struct RocNode {
    size: u64,
    name: RocStr,
    text: RocStr,
    kind: u8,
}

// SAFETY: it holds two `Str`s.
unsafe impl ambit_roc_abi::Element for RocNode {
    const REFCOUNTED: bool = true;
}

/// What `Mongo.run_host!` gives: the fields of the same alignment in alphabetical order, the
/// `Bool` last.
#[repr(C)]
pub struct RocMongo {
    count: u64,
    documents: RocList<RocList<RocNode>>,
    error_code: RocStr,
    error_message: RocStr,
    ok: bool,
}

/// What `Postgres.begin_host!`, `commit_host!` and `rollback_host!` give: `{ code : Str,
/// message : Str }`, an empty code when it went well.
#[repr(C)]
pub struct RocDone {
    code: RocStr,
    message: RocStr,
}

impl RocDone {
    fn of(result: Result<(), DbError>) -> Self {
        match result {
            Ok(()) => Self {
                code: RocStr::empty(),
                message: RocStr::empty(),
            },
            Err(e) => {
                tracing::warn!(code = e.code.as_str(), "transaction failed: {}", e.message);
                Self {
                    code: RocStr::new(&e.code),
                    message: RocStr::new(&e.message),
                }
            }
        }
    }
}

unsafe extern "C" {
    /// The app's settings decoder on the settings: `check_settings_for_host!` of
    /// `platforms/server/main.roc`. Empty when they fit, else one line per problem.
    fn roc_check_settings() -> RocStr;

    /// The app: `handle_for_host!` of `platforms/server/main.roc`.
    fn roc_handle(
        method: RocStr,
        path: RocStr,
        query: RocStr,
        headers: RocList<RocPair>,
        body: RocList<u8>,
    ) -> RocResponse;
}

/// What `HttpClient.send_host!` gives: 8-byte fields in alphabetical order, `status` (u16),
/// `ok` (bool) last.
#[repr(C)]
pub struct RocHttpResult {
    body: RocList<u8>,
    error_code: RocStr,
    error_message: RocStr,
    headers: RocList<RocPair>,
    status: u16,
    ok: bool,
}

/// Roc's `(Str, Str, Str)` for a credential reference and its public prefix.
#[repr(C)]
pub struct RocSecretHeader {
    name: RocStr,
    prefix: RocStr,
    setting: RocStr,
}

// SAFETY: the three Roc strings are stored in tuple order and hold references.
unsafe impl Element for RocSecretHeader {
    const REFCOUNTED: bool = true;
}

/// A punk app with its capabilities: an ambit server [`Handler`].
pub struct App {
    clock: Box<dyn Clock>,
    random: Box<dyn Random>,
    kv: Box<dyn Kv>,
    database: Box<dyn Database>,
    documents: Box<dyn Documents>,
    http_client: Box<dyn HttpClient>,
    settings: Settings,
    limits: Limits,
    capabilities_json: Option<Box<str>>,
    query_sql: Arc<QuerySql>,
    default_request_timeout: bool,
    health_paths: health::Paths,
    health_cache: health::Cache,
    postgres_required: bool,
    mongo_required: bool,
    #[cfg(any(feature = "otel", test))]
    telemetry: telemetry::ingress::Ingress,
}

impl App {
    /// The app, with everything it may use. `settings` are what its `Config` decoder reads; they
    /// are checked here, so a server whose settings don't fit the app doesn't start.
    pub fn new(
        clock: impl Clock,
        random: impl Random,
        kv: impl Kv,
        settings: Settings,
    ) -> Result<Self, BadSettings> {
        let app = Self {
            clock: Box::new(clock),
            random: Box::new(random),
            kv: Box::new(kv),
            database: Box::new(database::NoDatabase),
            documents: Box::new(documents::NoDocuments),
            http_client: Box::new(http_client::NoHttpClient),
            settings,
            limits: Limits::default(),
            capabilities_json: None,
            query_sql: Arc::default(),
            default_request_timeout: true,
            health_paths: health::Paths::default(),
            health_cache: health::Cache::default(),
            postgres_required: false,
            mongo_required: false,
            #[cfg(any(feature = "otel", test))]
            telemetry: telemetry::ingress::Ingress::default(),
        };
        // SAFETY: the app's settings check takes nothing and returns a `Str`, which we own; the
        // one hosted function it calls finds the app set by `with_app`.
        let problems = with_app(&app, || unsafe { roc_check_settings() });
        if problems.as_str().is_empty() {
            Ok(app)
        } else {
            Err(BadSettings {
                problems: problems.as_str().lines().map(str::to_owned).collect(),
            })
        }
    }

    /// Enables host-owned request telemetry using an installed runtime. Keep
    /// that runtime alive and shut it down only after handlers have drained.
    /// A runtime without an endpoint retains the disabled request path.
    #[cfg(any(feature = "otel", test))]
    pub fn with_telemetry(mut self, runtime: &telemetry::Runtime) -> Self {
        self.telemetry = telemetry::ingress::Ingress::new(runtime);
        self
    }

    /// The app, with the database its `Postgres` queries run on. Without one, every query
    /// fails with `PgErr { code = "08000", .. }`.
    /// Validates the database declarations if the app already has a capabilities manifest.
    pub fn with_database(mut self, database: impl Database) -> Result<Self, BadSettings> {
        if let Some(json) = self.capabilities_json.as_deref() {
            self.query_sql = Arc::new(Self::render_database_queries(&database, json)?);
        }
        self.database = Box::new(database);
        self.postgres_required = true;
        Ok(self)
    }

    /// The app, with the document database its `Mongo` operations run on. Without one, every
    /// operation fails with `MongoErr { code = "6", .. }`.
    pub fn with_documents(mut self, documents: impl Documents) -> Self {
        self.documents = Box::new(documents);
        self.mongo_required = true;
        self
    }

    /// The app, with the outbound HTTP client its `HttpClient` calls run on. Without one, every
    /// outbound request fails with `HttpErr { code = "not_allowed", .. }`.
    pub fn with_http_client(mut self, client: impl HttpClient) -> Self {
        self.http_client = Box::new(client);
        self
    }

    /// Applies resource limits from `capabilities.json` (`Limits::from_capabilities_json`):
    /// `request_body` rejects oversized bodies with `413 Payload Too Large` before invoking the
    /// app, `request_memory` bounds the Roc memory one request holds on its worker thread
    /// (ADR 0009), and `request_timeout` bounds incoming request execution (default 30 s,
    /// answering `504 Gateway Timeout` when cut off; ADR 0010). The deployment applies `memory`.
    pub fn with_limits(mut self, limits: Limits) -> Self {
        self.limits = limits;
        self
    }

    /// Applies the limits from the app's `capabilities.json` and validates its database
    /// declarations against the installed database. [`App::with_database`] performs that
    /// validation if the database is installed later.
    pub fn with_capabilities_json(mut self, json: &str) -> Result<Self, BadSettings> {
        self.health_paths =
            health::Paths::from_capabilities_json(json).map_err(|e| BadSettings {
                problems: vec![format!("capabilities.json: {e}")],
            })?;
        let manifest =
            capabilities::Json::parse(json).map_err(|e| BadSettings { problems: vec![e] })?;
        for (name, required) in [
            ("postgres", &mut self.postgres_required),
            ("mongo", &mut self.mongo_required),
        ] {
            *required |= manifest.get("server").and_then(|s| s.get(name))
                == Some(&capabilities::Json::Bool(true))
                || manifest
                    .get("capabilities")
                    .and_then(|c| c.get(name))
                    .is_some();
        }
        let limits = Limits::from_capabilities_json(json).map_err(|e| BadSettings {
            problems: vec![format!("capabilities.json: {e}")],
        })?;
        capabilities::validate_postgres_keys(&manifest).map_err(|message| BadSettings {
            problems: vec![format!("capabilities.json: P0502: {message}")],
        })?;
        self.query_sql = Arc::new(Self::render_database_queries(self.database.as_ref(), json)?);
        self.capabilities_json = Some(json.into());
        Ok(self.with_limits(limits))
    }

    fn render_database_queries(
        database: &dyn Database,
        json: &str,
    ) -> Result<QuerySql, BadSettings> {
        database
            .render_manifest_queries(json)
            .map_err(|e| BadSettings {
                problems: vec![format!("capabilities.json: {e}")],
            })
    }

    /// The resource limits configured on this app.
    pub fn limits(&self) -> Limits {
        self.limits
    }

    /// Disables the default 30 s wall-clock request deadline unless `limits.request_timeout` is
    /// explicitly set. Used by deterministic `Sim` runs so slow machines never cause spurious
    /// timeouts (ADR 0010).
    #[cfg(feature = "sim")]
    pub(crate) fn without_default_request_timeout(mut self) -> Self {
        self.default_request_timeout = false;
        self
    }

    fn effective_request_timeout(&self) -> Option<Duration> {
        self.limits.request_timeout.or(self
            .default_request_timeout
            .then_some(DEFAULT_REQUEST_TIMEOUT))
    }
}

fn check_request_body(limits: Limits, body_len: usize) -> Option<Response> {
    let max = limits.request_body?;
    if body_len <= max {
        return None;
    }
    let mut response = Response::new(b"payload too large\n".to_vec());
    *response.status_mut() = StatusCode::PAYLOAD_TOO_LARGE;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/plain; charset=utf-8"),
    );
    Some(response)
}

impl Handler for App {
    fn handle(&self, req: Request) -> Response {
        if self.health_paths.is_live(req.uri().path()) {
            return health::response(true);
        }
        if self.health_paths.is_ready(req.uri().path()) {
            return health::response(self.health_cache.ready(|| {
                with_request_deadline(Duration::from_secs(1), || {
                    (!self.postgres_required || self.database.ping().is_ok())
                        && (!self.mongo_required || self.documents.ping().is_ok())
                })
            }));
        }
        #[cfg(any(feature = "otel", test))]
        let trace = self.telemetry.begin(&req, self.random.as_ref());
        if let Some(rejected) = check_request_body(self.limits, req.body().len()) {
            #[cfg(any(feature = "otel", test))]
            if let Some(trace) = trace {
                trace.finish(rejected.status().as_u16(), None);
            }
            return rejected;
        }
        let memory_limit = self.limits.request_memory;
        let timeout = self.effective_request_timeout();
        let start = Instant::now();
        let deadline = timeout.map(|limit| (limit, start + limit));
        let before = thread_live_bytes();
        #[cfg(any(feature = "otel", test))]
        let mut failure = None;
        let response = with_app(self, || {
            // Arguments are prepared on the host stack while allocations belong to the
            // request. Roc takes ownership once invoked, and the boundary frees the
            // remaining request allocations if Roc traps.
            let answer = ambit_roc_abi::request::guarded_with_args(
                memory_limit,
                deadline,
                || {
                    let headers = req
                        .headers()
                        .iter()
                        .map(|(name, value)| RocPair {
                            first: RocStr::new(name.as_str()),
                            second: RocStr::new(&String::from_utf8_lossy(value.as_bytes())),
                        })
                        .collect();
                    (
                        RocStr::new(req.method().as_str()),
                        RocStr::new(req.uri().path()),
                        RocStr::new(req.uri().query().unwrap_or("")),
                        RocList::from_vec(headers),
                        RocList::from_bytes(req.body()),
                    )
                },
                |(method, path, query, headers, body)| {
                    // SAFETY: the app owns these five arguments and returns a response
                    // we own. Its hosted functions find the app set by `with_app`.
                    unsafe { roc_handle(method, path, query, headers, body) }
                },
            );
            match answer {
                Ok(response) => {
                    if let Some((limit, at)) = deadline
                        && Instant::now() > at
                    {
                        let elapsed = start.elapsed();
                        tracing::warn!(
                            method = req.method().as_str(),
                            path = %sanitize_log(req.uri().path()),
                            timeout_ms = limit.as_millis() as u64,
                            elapsed_ms = elapsed.as_millis() as u64,
                            "the request exceeded its timeout before completing (limit {} ms, elapsed {} ms)",
                            limit.as_millis(),
                            elapsed.as_millis()
                        );
                    }
                    to_http(&response)
                }
                Err(trap) => {
                    #[cfg(any(feature = "otel", test))]
                    {
                        failure = Some(telemetry::ingress::trap_failure(&trap));
                    }
                    trap_response(
                        req.method().as_str(),
                        req.uri().path(),
                        start.elapsed(),
                        trap,
                    )
                }
            }
        });
        let leaked = thread_live_bytes() - before;
        if leaked != 0 {
            tracing::warn!(
                bytes = leaked,
                "the app did not free all it allocated for a request"
            );
        }
        #[cfg(any(feature = "otel", test))]
        if let Some(trace) = trace {
            trace.finish(response.status().as_u16(), failure);
        }
        response
    }
}

fn trap_response(method: &str, path: &str, elapsed: Duration, trap: Trap) -> Response {
    match trap {
        Trap::Timeout(limit) => {
            tracing::error!(
                method,
                path = %sanitize_log(path),
                timeout_ms = limit.as_millis() as u64,
                elapsed_ms = elapsed.as_millis() as u64,
                "the request timed out (limit {} ms, elapsed {} ms)",
                limit.as_millis(),
                elapsed.as_millis()
            );
            gateway_timeout()
        }
        other => {
            tracing::error!(
                method,
                path = %sanitize_log(path),
                "{}",
                sanitize_log(&other.to_string())
            );
            internal_error()
        }
    }
}

/// The app's response as an HTTP response. A status or header HTTP can't carry becomes a 500:
/// the app can't smuggle a line break into a header.
fn to_http(response: &RocResponse) -> Response {
    let Ok(status) = StatusCode::from_u16(response.status) else {
        tracing::error!(
            status = response.status,
            "the app answered with an invalid status"
        );
        return internal_error();
    };
    let mut http = Response::new(response.body.as_slice().to_vec());
    *http.status_mut() = status;
    for pair in response.headers.as_slice() {
        let name = HeaderName::from_bytes(pair.first.as_bytes());
        let value = HeaderValue::from_bytes(pair.second.as_bytes());
        match (name, value) {
            (Ok(name), Ok(value)) => {
                http.headers_mut().append(name, value);
            }
            _ => {
                tracing::error!(
                    name = pair.first.as_str(),
                    "the app answered with an invalid header"
                );
                return internal_error();
            }
        }
    }
    http
}

/// An HTTP response as the app's `Http.Response`, for a simulation that sent the request.
#[cfg(feature = "sim")]
fn to_roc_response(response: Response) -> RocResponse {
    let status = response.status().as_u16();
    let headers = response
        .headers()
        .iter()
        .map(|(name, value)| RocPair {
            first: RocStr::new(name.as_str()),
            second: RocStr::new(&String::from_utf8_lossy(value.as_bytes())),
        })
        .collect();
    RocResponse {
        body: RocList::from_vec(response.into_body()),
        headers: RocList::from_vec(headers),
        status,
    }
}

fn internal_error() -> Response {
    let mut response = Response::new(b"internal error\n".to_vec());
    *response.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/plain; charset=utf-8"),
    );
    response
}

fn gateway_timeout() -> Response {
    let mut response = Response::new(b"request timed out\n".to_vec());
    *response.status_mut() = StatusCode::GATEWAY_TIMEOUT;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/plain; charset=utf-8"),
    );
    response
}

// --- Settings ------------------------------------------------------------------------------------

/// The settings the wiring gives the app: names with their text, which the app's `Config`
/// decoder reads and types. The wiring picks them, so the app sees only these: `from_env` takes
/// the environment variables it names, not the whole environment.
///
/// Its `Debug` shows the names only: a setting may be a secret.
#[derive(Clone, Default)]
pub struct Settings {
    pairs: Vec<(String, String)>,
    args: Vec<String>,
}

impl Settings {
    /// No settings.
    pub fn new() -> Self {
        Self::default()
    }

    /// These settings, and `name` with this value (replacing one of that name).
    pub fn set(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        let name = name.into();
        self.pairs.retain(|(n, _)| *n != name);
        self.pairs.push((name, value.into()));
        self
    }

    /// The environment variables with these names that are set (and valid UTF-8). One that
    /// isn't set is left out: the app's decoder says whether it needs it.
    pub fn from_env(names: &[&str]) -> Self {
        names
            .iter()
            .fold(Self::new(), |settings, name| match std::env::var(name) {
                Ok(value) => settings.set(*name, value),
                Err(_) => settings,
            })
    }

    /// Settings from the named environment variables and the arguments after the program name.
    pub fn from_process(names: &[&str]) -> std::io::Result<Self> {
        Self::from_env(names).with_args(std::env::args_os().skip(1))
    }

    /// Appends UTF-8 command-line arguments (numbered from 1, matching argv after argv[0]).
    pub(crate) fn with_args(
        mut self,
        args: impl IntoIterator<Item = std::ffi::OsString>,
    ) -> std::io::Result<Self> {
        for (index, arg) in args.into_iter().enumerate() {
            self.args.push(arg.into_string().map_err(|_| {
                std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    format!("argument {} is not valid UTF-8", index + 1),
                )
            })?);
        }
        Ok(self)
    }

    /// The names of the settings, in order.
    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.pairs.iter().map(|(name, _)| name.as_str())
    }
}

impl std::fmt::Debug for Settings {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.names()).finish()
    }
}

/// Settings that don't fit the app: one problem per setting that is missing or wrong. The
/// messages never hold the value of a `Config.secret`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BadSettings {
    pub problems: Vec<String>,
}

impl std::fmt::Display for BadSettings {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "the settings don't fit the app: {}",
            self.problems.join("; ")
        )
    }
}

impl std::error::Error for BadSettings {}

/// Resource limits from `capabilities.json` (declared under `[limits]` in `punk.toml`). The
/// server applies `request_memory`, `request_body`, and `request_timeout` ([`App::with_limits`]).
/// The deployment applies `memory`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Limits {
    pub memory: Option<u64>,
    pub request_memory: Option<usize>,
    pub request_timeout: Option<std::time::Duration>,
    pub request_body: Option<usize>,
}

impl Limits {
    /// Reads the optional `"limits"` object from `capabilities.json`.
    pub fn from_capabilities_json(json: &str) -> Result<Self, String> {
        let mut limits = Self::default();
        for (key, val) in capabilities::limits(json)? {
            let val = val.as_str();
            match key.as_str() {
                "memory" => limits.memory = Some(parse_bytes(val)?),
                "request-memory" => {
                    let bytes = parse_bytes(val)?;
                    limits.request_memory = Some(
                        usize::try_from(bytes)
                            .map_err(|_| format!("request-memory limit too large: {val:?}"))?,
                    );
                }
                "request-timeout" => {
                    let timeout = parse_duration(val)?;
                    if timeout.is_zero() {
                        return Err(format!(
                            "request-timeout must be greater than zero: {val:?}"
                        ));
                    }
                    limits.request_timeout = Some(timeout);
                }
                "request-body" => {
                    let bytes = parse_bytes(val)?;
                    limits.request_body = Some(
                        usize::try_from(bytes)
                            .map_err(|_| format!("request-body limit too large: {val:?}"))?,
                    );
                }
                other => return Err(format!("capabilities.json: unknown limit {other:?}")),
            }
        }
        Ok(limits)
    }
}

fn parse_bytes(s: &str) -> Result<u64, String> {
    let split = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
    let n: u64 = s[..split]
        .parse()
        .map_err(|_| format!("invalid byte size {s:?}"))?;
    let mult: u64 = match &s[split..] {
        "" => 1,
        "Ki" => 1024,
        "Mi" => 1024 * 1024,
        "Gi" => 1024 * 1024 * 1024,
        suffix => return Err(format!("unknown byte unit {suffix:?} in {s:?}")),
    };
    n.checked_mul(mult)
        .ok_or_else(|| format!("byte size overflow in {s:?}"))
}

fn parse_duration(s: &str) -> Result<std::time::Duration, String> {
    let split = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
    let n: u64 = s[..split]
        .parse()
        .map_err(|_| format!("invalid duration {s:?}"))?;
    match &s[split..] {
        "ms" => Ok(std::time::Duration::from_millis(n)),
        "s" => Ok(std::time::Duration::from_secs(n)),
        "m" => n
            .checked_mul(60)
            .map(std::time::Duration::from_secs)
            .ok_or_else(|| format!("duration overflow in {s:?}")),
        suffix => Err(format!("unknown duration unit {suffix:?} in {s:?}")),
    }
}

// --- The app that's running on this thread ------------------------------------------------------

thread_local! {
    /// The app handling a request on this thread, or null between requests. Each request runs
    /// on one thread from start to end, so the hosted functions find their app here.
    static CURRENT: Cell<*const App> = const { Cell::new(std::ptr::null()) };
}

thread_local! {
    /// The transaction of `Db.transaction!` that is open on this thread, with its settings.
    static OPEN: RefCell<Option<Open>> = const { RefCell::new(None) };
}

struct Open {
    settings: Vec<(String, String)>,
    transaction: Box<dyn Transaction>,
}

thread_local! {
    /// The transaction of `Mongo.transaction!` that is open on this thread.
    static OPEN_DOCUMENTS: RefCell<Option<Box<dyn DocumentsTransaction>>> = const { RefCell::new(None) };
}

fn with_app<R>(app: &App, f: impl FnOnce() -> R) -> R {
    struct Reset(*const App);
    impl Drop for Reset {
        fn drop(&mut self) {
            // A transaction doesn't outlive its request: one the app left open rolls back.
            if OPEN.with(|o| o.borrow_mut().take()).is_some() {
                tracing::warn!("the app left a transaction open: it was rolled back");
            }
            if let Some(open) = OPEN_DOCUMENTS.with(|o| o.borrow_mut().take()) {
                tracing::warn!("the app left a Mongo transaction open: it was rolled back");
                let _ = open.rollback();
            }
            CURRENT.with(|c| c.set(self.0));
        }
    }
    let _reset = Reset(CURRENT.with(|c| c.replace(app)));
    f()
}

/// Gives a hosted function the app whose request is running. Each effect of the app passes
/// here, so this is where a simulation's `Sim.together!` may let another request go first.
fn app<R>(f: impl FnOnce(&App) -> R) -> R {
    sim::before_effect();
    with_current_app(f).unwrap_or_else(|| {
        eprintln!("Host error: the app used an effect outside a request");
        std::process::abort();
    })
}

/// Inspect an existing app without introducing a simulation scheduling point.
/// Telemetry is optional even for hosted calls that work without an app.
fn with_current_app<R>(f: impl FnOnce(&App) -> R) -> Option<R> {
    let ptr = CURRENT.with(Cell::get);
    if ptr.is_null() {
        return None;
    }
    // SAFETY: `with_app` set it from a reference that lives until it returns, and resets it on
    // the way out; `App` is only read.
    Some(f(unsafe { &*ptr }))
}

// --- The runtime: memory and crashes ------------------------------------------------------------

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_alloc")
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
pub extern "C" fn roc_alloc(length: usize, alignment: usize) -> *mut u8 {
    ambit_roc_abi::allocate(length, alignment)
}

/// # Safety
/// `ptr` came from `roc_alloc` or `roc_realloc` with this alignment.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_dealloc")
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
pub unsafe extern "C" fn roc_dealloc(ptr: *mut u8, alignment: usize) {
    // SAFETY: by the caller's promise.
    unsafe { ambit_roc_abi::deallocate(ptr, alignment) }
}

/// # Safety
/// `ptr` came from `roc_alloc` or `roc_realloc` with this alignment.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_realloc")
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
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_dbg")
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
pub unsafe extern "C" fn roc_dbg(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    let message = unsafe { text(bytes, len) };
    tracing::debug!("dbg: {}", sanitize_log(&message));
}

/// # Safety
/// `bytes` points at `len` bytes.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_expect_failed")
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
pub unsafe extern "C" fn roc_expect_failed(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    let message = unsafe { text(bytes, len) };
    tracing::error!("expect failed: {}", sanitize_log(message.trim()));
}

/// A crash (an integer overflow, `crash`, another trap) can't unwind through the app. Inside a
/// request it ends that request with a 500 (ADR 0009): `ambit_roc_abi::request` jumps back to
/// where the host called the app and frees what the request allocated. Outside a request
/// (startup) the server stops; whatever runs it starts it again.
///
/// # Safety
/// `bytes` points at `len` bytes.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_crashed")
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
pub unsafe extern "C" fn roc_crashed(bytes: *const u8, len: usize) {
    // SAFETY: by the caller's promise.
    // Escapes to the request's boundary, if there is one (which logs the trap). Nothing here
    // needs dropping before that.
    ambit_roc_abi::request::crashed(unsafe { std::slice::from_raw_parts(bytes, len) });
    let message = unsafe { text(bytes, len) };
    let message = sanitize_log(&message);
    tracing::error!("the app crashed: {message}");
    eprintln!("Roc crashed: {message}");
    std::process::abort();
}

// --- Hosted functions: the effects of platforms/server/*.roc ------------------------------------
//
// Each takes its arguments with Roc's C ABI. A `RocStr` argument is owned: it is freed (its
// reference given back) when it goes out of scope here.

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_clock_now")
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
pub extern "C" fn roc_clock_now() -> i64 {
    let _hosted = ambit_roc_abi::request::hosted();
    app(|app| match app.clock.now().duration_since(UNIX_EPOCH) {
        Ok(since) => since.as_millis() as i64,
        Err(before) => -(before.duration().as_millis() as i64),
    })
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_random_u64")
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
pub extern "C" fn roc_random_u64() -> u64 {
    let _hosted = ambit_roc_abi::request::hosted();
    app(|app| app.random.u64())
}

/// `Secret.verify_hmac_sha256_host!`: 1 when `mac` is the HMAC-SHA256 of `input` with `key`,
/// 0 otherwise. The comparison takes the same time wherever the bytes differ. A key shorter than
/// 32 bytes never verifies (RFC 7518, section 3.2); `Config.signingKey` refuses one at start.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_secret_verify_hmac_sha256")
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
pub extern "C" fn roc_secret_verify_hmac_sha256(
    key: RocStr,
    input: RocList<u8>,
    mac: RocList<u8>,
) -> u8 {
    let _hosted = ambit_roc_abi::request::hosted();
    let accepted = verify_hmac_sha256(key.as_bytes(), input.as_slice(), mac.as_slice());
    #[cfg(any(feature = "otel", test))]
    let _ = with_current_app(|app| app.telemetry.verification(accepted));
    u8::from(accepted)
}

/// `Secret.sign_hmac_sha256_host!`: the 32-byte HMAC-SHA256 of `input` with `key`, or an empty
/// list for a key shorter than 32 bytes (RFC 7518, section 3.2), which `Jwt.signed` refuses. The
/// key never leaves the host.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_secret_sign_hmac_sha256")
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
pub extern "C" fn roc_secret_sign_hmac_sha256(key: RocStr, input: RocList<u8>) -> RocList<u8> {
    let _hosted = ambit_roc_abi::request::hosted();
    match sign_hmac_sha256(key.as_bytes(), input.as_slice()) {
        Some(mac) => RocList::from_bytes(&mac),
        None => RocList::from_bytes(&[]),
    }
}

/// The smallest key `Secret.verifyHmacSha256!` and `Secret.signHmacSha256!` take: the size of
/// SHA-256's output.
const MIN_KEY_BYTES: usize = 32;

/// The HMAC-SHA256 of `input` with `key`, or `None` for a key shorter than `MIN_KEY_BYTES`.
fn sign_hmac_sha256(key: &[u8], input: &[u8]) -> Option<[u8; 32]> {
    if key.len() < MIN_KEY_BYTES {
        return None;
    }
    Some(hmac_sha256(key, input))
}

/// The HMAC-SHA256 of `input` with a key of any length: the one implementation behind
/// `Secret.signHmacSha256!` and `Sim.signedToken!`.
pub(crate) fn hmac_sha256(key: &[u8], input: &[u8]) -> [u8; 32] {
    use hmac::{Hmac, KeyInit, Mac};
    let mut mac = <Hmac<sha2::Sha256> as KeyInit>::new_from_slice(key)
        .expect("HMAC takes a key of any length");
    mac.update(input);
    mac.finalize().into_bytes().into()
}

fn verify_hmac_sha256(key: &[u8], input: &[u8], mac: &[u8]) -> bool {
    use hmac::{Hmac, KeyInit, Mac};
    if key.len() < MIN_KEY_BYTES {
        return false;
    }
    let Ok(mut check) = <Hmac<sha2::Sha256> as KeyInit>::new_from_slice(key) else {
        return false;
    };
    check.update(input);
    // `verify_slice` compares in constant time and refuses a MAC of another length.
    check.verify_slice(mac).is_ok()
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_config_settings")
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
pub extern "C" fn roc_config_settings() -> RocList<RocPair> {
    let _hosted = ambit_roc_abi::request::hosted();
    app(|app| {
        RocList::from_vec(
            app.settings
                .pairs
                .iter()
                .map(|(name, value)| RocPair {
                    first: RocStr::new(name),
                    second: RocStr::new(value),
                })
                // Startup.roc reserves a NUL name for arguments in the existing
                // settings ABI. A process environment name cannot contain NUL.
                .chain(app.settings.args.iter().map(|arg| RocPair {
                    first: RocStr::new("\0"),
                    second: RocStr::new(arg),
                }))
                .collect(),
        )
    })
}

/// Returns true and arms `Trap::Timeout` when the running request's deadline has elapsed.
///
/// Hosted functions also mark a timeout when a capability returns an error after the deadline: any
/// error coinciding with an expired deadline intentionally becomes `504` under ADR 0010's "cut off
/// at the deadline" rule (whereas a call that succeeds past the deadline still lets the handler
/// deliver its finished response with a warning log).
fn request_timed_out() -> bool {
    if ambit_roc_abi::request::deadline_elapsed() {
        ambit_roc_abi::request::mark_timeout();
        true
    } else {
        false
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
    unsafe(export_name = "__ambit_roc_host_roc_kv_get")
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
pub extern "C" fn roc_kv_get(key: RocStr) -> RocFound {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocFound {
            text: RocStr::new("request timed out"),
            code: 2,
        };
    }
    app(|app| match app.kv.get(key.as_bytes()) {
        Ok(None) => RocFound {
            text: RocStr::empty(),
            code: 0,
        },
        Ok(Some(value)) => match String::from_utf8(value) {
            Ok(text) => RocFound {
                text: RocStr::new(&text),
                code: 1,
            },
            Err(_) => RocFound {
                text: RocStr::new("the stored value is not UTF-8 text"),
                code: 2,
            },
        },
        Err(e) => RocFound {
            text: RocStr::new(&e.to_string()),
            code: 2,
        },
    })
}

/// `Kv.put!`: the value comes first in Roc, so that punk writes `Kv.put! key value`.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_kv_put")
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
pub extern "C" fn roc_kv_put(value: RocStr, key: RocStr) -> RocTry {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocTry::err(RocStr::new("request timed out"));
    }
    app(|app| match app.kv.put(key.as_bytes(), value.as_bytes()) {
        Ok(()) => RocTry::ok_unit(),
        Err(e) => RocTry::err(RocStr::new(&e.to_string())),
    })
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_kv_delete")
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
pub extern "C" fn roc_kv_delete(key: RocStr) -> RocTry {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocTry::err(RocStr::new("request timed out"));
    }
    app(|app| match app.kv.delete(key.as_bytes()) {
        Ok(()) => RocTry::ok_unit(),
        Err(e) => RocTry::err(RocStr::new(&e.to_string())),
    })
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_log_info")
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
pub extern "C" fn roc_log_info(message: RocStr) {
    let _hosted = ambit_roc_abi::request::hosted();
    tracing::info!("{}", sanitize_log(message.as_str()));
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_log_warn")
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
pub extern "C" fn roc_log_warn(message: RocStr) {
    let _hosted = ambit_roc_abi::request::hosted();
    tracing::warn!("{}", sanitize_log(message.as_str()));
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_log_error")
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
pub extern "C" fn roc_log_error(message: RocStr) {
    let _hosted = ambit_roc_abi::request::hosted();
    tracing::error!("{}", sanitize_log(message.as_str()));
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_http_send")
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
pub extern "C" fn roc_http_send(
    method: RocStr,
    url: RocStr,
    headers: RocList<RocPair>,
    body: RocList<u8>,
) -> RocHttpResult {
    let _hosted = ambit_roc_abi::request::hosted();
    send_http(method, url, headers, body, &[])
}

#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_http_send_with_secrets")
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
pub extern "C" fn roc_http_send_with_secrets(
    method: RocStr,
    url: RocStr,
    headers: RocList<RocPair>,
    body: RocList<u8>,
    secrets: RocList<RocSecretHeader>,
) -> RocHttpResult {
    let _hosted = ambit_roc_abi::request::hosted();
    send_http(method, url, headers, body, secrets.as_slice())
}

fn send_http(
    method: RocStr,
    url: RocStr,
    headers: RocList<RocPair>,
    body: RocList<u8>,
    secrets: &[RocSecretHeader],
) -> RocHttpResult {
    if request_timed_out() {
        return RocHttpResult {
            body: RocList::empty(),
            error_code: RocStr::new("timeout"),
            error_message: RocStr::new("request timed out"),
            headers: RocList::empty(),
            status: 0,
            ok: false,
        };
    }
    #[allow(unused_mut)]
    let mut request = OutboundRequest {
        method: method.as_str().to_owned(),
        url: url.as_str().to_owned(),
        headers: headers
            .as_slice()
            .iter()
            .filter(|p| !http_client::is_trace_header(p.first.as_str()))
            .map(|p| (p.first.as_str().to_owned(), p.second.as_str().to_owned()))
            .collect(),
        body: body.as_slice().to_vec(),
    };
    let result = app(|app| {
        #[cfg(any(feature = "otel", test))]
        let scope = telemetry::outbound::begin(
            &app.telemetry,
            app.random.as_ref(),
            app.capabilities_json.as_deref(),
            &request.method,
            &request.url,
        );
        #[cfg(any(feature = "otel", test))]
        if let Some(scope) = &scope {
            request
                .headers
                .push(("traceparent".into(), scope.traceparent.clone()));
        }
        let result = (|| {
            if secrets
                .iter()
                .any(|header| http_client::is_trace_header(header.name.as_str()))
            {
                return Err(HttpError::new(
                    "invalid_request",
                    "distributed context headers are managed by the host",
                ));
            }
            if secrets.is_empty() {
                return app.http_client.send(&request);
            }
            let secrets: Vec<SecretHeader> = secrets
                .iter()
                .map(|header| SecretHeader {
                    name: header.name.as_str().to_owned(),
                    prefix: header.prefix.as_str().to_owned(),
                    setting: header.setting.as_str().to_owned(),
                })
                .collect();
            app.http_client
                .send_with_secrets(&request, &secrets, &|name| {
                    app.settings
                        .pairs
                        .iter()
                        .find_map(|(key, value)| (key == name).then_some(value.as_str()))
                })
        })();
        #[cfg(any(feature = "otel", test))]
        if let Some(scope) = scope {
            scope.finish(&result);
        }
        result
    });
    match result {
        Ok(resp) => RocHttpResult {
            body: RocList::from_bytes(&resp.body),
            error_code: RocStr::empty(),
            error_message: RocStr::empty(),
            headers: RocList::from_vec(
                resp.headers
                    .iter()
                    .map(|(k, v)| RocPair {
                        first: RocStr::new(k),
                        second: RocStr::new(v),
                    })
                    .collect(),
            ),
            status: resp.status,
            ok: true,
        },
        Err(err) => {
            if ambit_roc_abi::request::deadline_elapsed() {
                ambit_roc_abi::request::mark_timeout();
            }
            RocHttpResult {
                body: RocList::empty(),
                error_code: RocStr::new(&err.code),
                error_message: RocStr::new(&err.message),
                headers: RocList::empty(),
                status: 0,
                ok: false,
            }
        }
    }
}

/// `Postgres.run_host!`: runs one query on the app's database, with the settings of its
/// transaction (from `Db.runAs!`; none for other queries). The arguments come in the order of
/// `Postgres.roc`.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_pg_run")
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
pub extern "C" fn roc_pg_run(
    settings: RocList<RocPair>,
    params: RocList<RocCell>,
    query: RocStr,
) -> RocRun {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return run_failed(&DbError::new("57014", "request timed out"));
    }
    let settings: Vec<(String, String)> = settings
        .as_slice()
        .iter()
        .map(|s| (s.first.as_str().to_owned(), s.second.as_str().to_owned()))
        .collect();
    let mut values = Vec::with_capacity(params.as_slice().len());
    for (i, param) in params.as_slice().iter().enumerate() {
        match database::from_cell(param.kind, param.text.as_str()) {
            Some(value) => values.push(value),
            None => {
                return run_failed(&DbError::new(
                    "22000",
                    format!("parameter ${} is broken", i + 1),
                ));
            }
        }
    }
    let result = app(|app| {
        #[cfg(any(feature = "otel", test))]
        let trace = telemetry::queries::begin(
            &app.telemetry,
            app.random.as_ref(),
            query.as_str(),
            &app.query_sql,
        );
        let result = (|| {
            let sql = database::resolve_query(&app.query_sql, query.as_str())?;
            OPEN.with(|open| match open.borrow_mut().as_mut() {
                None => app.database.run_as(&settings, sql, &values),
                Some(open) if open.settings == settings => open.transaction.run(sql, &values),
                Some(_) => Err(DbError::new(
                    "25000",
                    "a query in a transaction runs as the user of the transaction",
                )),
            })
        })();
        #[cfg(any(feature = "otel", test))]
        if let Some(trace) = trace {
            trace.finish(result.as_ref().err());
        }
        result
    });
    match result {
        Ok(rows) => RocRun {
            affected: rows.affected,
            columns: RocList::of_strs(&rows.columns),
            error_code: RocStr::empty(),
            error_message: RocStr::empty(),
            rows: RocList::from_vec(
                rows.rows
                    .iter()
                    .map(|row| {
                        RocList::from_vec(
                            row.iter()
                                .map(|value| {
                                    let (kind, text) = database::to_cell(value);
                                    RocCell {
                                        text: RocStr::new(&text),
                                        kind,
                                    }
                                })
                                .collect(),
                        )
                    })
                    .collect(),
            ),
            ok: true,
        },
        Err(e) => {
            if ambit_roc_abi::request::deadline_elapsed() {
                ambit_roc_abi::request::mark_timeout();
            }
            tracing::warn!(code = e.code.as_str(), "query failed: {}", e.message);
            run_failed(&e)
        }
    }
}

/// `Postgres.begin_host!`: begins the transaction of `Db.transaction!` or `Db.transactionAs!`,
/// with these settings. The queries of the app run in it until it ends. Transactions don't nest.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_pg_begin")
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
pub extern "C" fn roc_pg_begin(settings: RocList<RocPair>) -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocDone::of(Err(DbError::new("57014", "request timed out")));
    }
    let settings: Vec<(String, String)> = settings
        .as_slice()
        .iter()
        .map(|s| (s.first.as_str().to_owned(), s.second.as_str().to_owned()))
        .collect();
    let result = OPEN.with(|open| {
        let mut open = open.borrow_mut();
        if open.is_some() {
            return Err(DbError::new(
                "25001",
                "a transaction is open already: transactions don't nest",
            ));
        }
        let transaction = app(|app| app.database.begin(&settings))?;
        *open = Some(Open {
            settings,
            transaction,
        });
        Ok(())
    });
    if result.is_err() && ambit_roc_abi::request::deadline_elapsed() {
        ambit_roc_abi::request::mark_timeout();
    }
    RocDone::of(result)
}

/// `Postgres.commit_host!`: ends the open transaction, its changes hold.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_pg_commit")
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
pub extern "C" fn roc_pg_commit() -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocDone::of(Err(DbError::new("57014", "request timed out")));
    }
    let result = match OPEN.with(|open| open.borrow_mut().take()) {
        Some(open) => open.transaction.commit(),
        None => Err(DbError::new("25000", "no transaction is open")),
    };
    if result.is_err() && ambit_roc_abi::request::deadline_elapsed() {
        ambit_roc_abi::request::mark_timeout();
    }
    RocDone::of(result)
}

/// `Postgres.rollback_host!`: ends the open transaction, its changes go.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_pg_rollback")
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
pub extern "C" fn roc_pg_rollback() -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    RocDone::of(match OPEN.with(|open| open.borrow_mut().take()) {
        Some(open) => {
            drop(open);
            Ok(())
        }
        None => Err(DbError::new("25000", "no transaction is open")),
    })
}

/// `Mongo.begin_host!`: begins the transaction of `Mongo.transaction!`. The operations of the
/// app run in it until it ends. Transactions don't nest.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_mongo_begin")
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
pub extern "C" fn roc_mongo_begin() -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocDone::of(Err(DbError::new("50", "request timed out")));
    }
    let result = OPEN_DOCUMENTS.with(|open| {
        let mut open = open.borrow_mut();
        if open.is_some() {
            return Err(DbError::new(
                "20",
                "a Mongo transaction is open already: transactions don't nest",
            ));
        }
        *open = Some(app(|app| app.documents.begin())?);
        Ok(())
    });
    if result.is_err() && ambit_roc_abi::request::deadline_elapsed() {
        ambit_roc_abi::request::mark_timeout();
    }
    RocDone::of(result)
}

/// `Mongo.commit_host!`: ends the open transaction, its changes hold.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_mongo_commit")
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
pub extern "C" fn roc_mongo_commit() -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocDone::of(Err(DbError::new("50", "request timed out")));
    }
    let result = match OPEN_DOCUMENTS.with(|open| open.borrow_mut().take()) {
        Some(open) => open.commit(),
        None => Err(DbError::new("20", "no Mongo transaction is open")),
    };
    if result.is_err() && ambit_roc_abi::request::deadline_elapsed() {
        ambit_roc_abi::request::mark_timeout();
    }
    RocDone::of(result)
}

/// `Mongo.rollback_host!`: ends the open transaction, its changes go.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_mongo_rollback")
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
pub extern "C" fn roc_mongo_rollback() -> RocDone {
    let _hosted = ambit_roc_abi::request::hosted();
    RocDone::of(match OPEN_DOCUMENTS.with(|open| open.borrow_mut().take()) {
        Some(open) => open.rollback(),
        None => Err(DbError::new("20", "no Mongo transaction is open")),
    })
}

fn run_failed(e: &DbError) -> RocRun {
    RocRun {
        affected: 0,
        columns: RocList::empty(),
        error_code: RocStr::new(&e.code),
        error_message: RocStr::new(&e.message),
        rows: RocList::empty(),
        ok: false,
    }
}

// --- Mongo --------------------------------------------------------------------------------------

fn nodes_of(list: &RocList<RocNode>) -> Vec<documents::Node> {
    list.as_slice()
        .iter()
        .map(|n| documents::Node {
            kind: n.kind,
            name: n.name.as_str().to_owned(),
            size: n.size,
            text: n.text.as_str().to_owned(),
        })
        .collect()
}

fn roc_nodes(value: &Doc) -> RocList<RocNode> {
    let mut nodes = Vec::new();
    documents::value_to_nodes(value, "", &mut nodes);
    RocList::from_vec(
        nodes
            .into_iter()
            .map(|n| RocNode {
                size: n.size,
                name: RocStr::new(&n.name),
                text: RocStr::new(&n.text),
                kind: n.kind,
            })
            .collect(),
    )
}

/// What a Mongo operation gave: the documents it found, or how many it counted or changed.
enum MongoDone {
    Found(Vec<Doc>),
    Counted(u64),
}

/// `Mongo.run_host!`: one operation on the app's document database. `op` is 1 find, 2 count,
/// 3 insert, 4 insert if new, 5 update, 6 delete, 7 aggregate (the stages in `document`), 8 count
/// of an aggregation; the arguments come in the order of `Mongo.roc`.
#[cfg_attr(
    any(
        all(
            target_os = "linux",
            any(target_arch = "x86_64", target_arch = "aarch64")
        ),
        all(target_os = "hermit", target_arch = "x86_64")
    ),
    unsafe(export_name = "__ambit_roc_host_roc_mongo_run")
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
pub extern "C" fn roc_mongo_run(
    op: u8,
    collection: RocStr,
    filter: RocList<RocNode>,
    document: RocList<RocNode>,
    sort: RocList<RocNode>,
    skip: u64,
    limit: u64,
) -> RocMongo {
    let _hosted = ambit_roc_abi::request::hosted();
    if request_timed_out() {
        return RocMongo {
            count: 0,
            documents: RocList::empty(),
            error_code: RocStr::new("50"),
            error_message: RocStr::new("request timed out"),
            ok: false,
        };
    }
    let collection = collection.as_str();
    let filter = nodes_of(&filter);
    let document = nodes_of(&document);
    let sort = nodes_of(&sort);
    let result = documents::check_collection(collection).and_then(|()| {
        app(|app| {
            #[cfg(any(feature = "otel", test))]
            let trace = telemetry::queries::begin_mongo(&app.telemetry, app.random.as_ref(), op);
            let result = OPEN_DOCUMENTS.with(|open| {
                let open = open.borrow();
                // In a transaction, its operations go to it.
                let store: &dyn Documents = match open.as_deref() {
                    Some(transaction) => transaction,
                    None => &*app.documents,
                };
                let search = || -> Result<Search, DbError> {
                    Ok(Search {
                        filter: documents::filter_from_nodes(&filter)?,
                        sort: documents::sort_from_nodes(&sort)?,
                        skip,
                        limit: if limit == 0 { None } else { Some(limit) },
                    })
                };
                let object = || -> Result<Doc, DbError> {
                    match documents::value_from_nodes(&document)? {
                        object @ Doc::Object(_) => Ok(object),
                        _ => Err(DbError::new("2", "a document is an object")),
                    }
                };
                match op {
                    1 => store.find(collection, &search()?).map(MongoDone::Found),
                    2 => store.count(collection, &search()?).map(MongoDone::Counted),
                    3 => store
                        .insert(collection, &object()?)
                        .map(|()| MongoDone::Counted(1)),
                    4 => match store.insert(collection, &object()?) {
                        Ok(()) => Ok(MongoDone::Counted(1)),
                        Err(e) if e.code == "11000" => Ok(MongoDone::Counted(0)),
                        Err(e) => Err(e),
                    },
                    5 => store
                        .update(
                            collection,
                            &documents::filter_from_nodes(&filter)?,
                            &documents::changes_from_nodes(&document)?,
                        )
                        .map(MongoDone::Counted),
                    6 => store
                        .delete(collection, &documents::filter_from_nodes(&filter)?)
                        .map(MongoDone::Counted),
                    7 => store
                        .aggregate(
                            collection,
                            &search()?,
                            &documents::stages_from_nodes(&document)?,
                        )
                        .map(MongoDone::Found),
                    8 => store
                        .aggregate_count(
                            collection,
                            &search()?,
                            &documents::stages_from_nodes(&document)?,
                        )
                        .map(MongoDone::Counted),
                    other => Err(DbError::new("2", format!("no operation {other}"))),
                }
            });
            #[cfg(any(feature = "otel", test))]
            if let Some(trace) = trace {
                trace.finish(result.as_ref().err());
            }
            result
        })
    });
    match result {
        Ok(MongoDone::Found(found)) => RocMongo {
            count: found.len() as u64,
            documents: RocList::from_vec(found.iter().map(roc_nodes).collect()),
            error_code: RocStr::empty(),
            error_message: RocStr::empty(),
            ok: true,
        },
        Ok(MongoDone::Counted(count)) => RocMongo {
            count,
            documents: RocList::empty(),
            error_code: RocStr::empty(),
            error_message: RocStr::empty(),
            ok: true,
        },
        Err(e) => {
            if ambit_roc_abi::request::deadline_elapsed() {
                ambit_roc_abi::request::mark_timeout();
            }
            tracing::warn!(
                code = e.code.as_str(),
                "mongo operation failed: {}",
                e.message
            );
            RocMongo {
                count: 0,
                documents: RocList::empty(),
                error_code: RocStr::new(&e.code),
                error_message: RocStr::new(&e.message),
                ok: false,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{sign_hmac_sha256, verify_hmac_sha256};

    fn hex(text: &str) -> Vec<u8> {
        (0..text.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
            .collect()
    }

    // RFC 4231, test cases 6 and 7: the ones with a key of at least 32 bytes.
    const KEY: [u8; 131] = [0xaa; 131];
    const INPUT_6: &[u8] = b"Test Using Larger Than Block-Size Key - Hash Key First";
    const MAC_6: &str = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54";
    const INPUT_7: &[u8] = b"This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.";
    const MAC_7: &str = "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2";

    #[test]
    fn rfc_4231_vectors_verify() {
        assert!(verify_hmac_sha256(&KEY, INPUT_6, &hex(MAC_6)));
        assert!(verify_hmac_sha256(&KEY, INPUT_7, &hex(MAC_7)));
    }

    #[test]
    fn rfc_4231_vectors_sign_and_verify_round_trip() {
        assert_eq!(
            sign_hmac_sha256(&KEY, INPUT_6).unwrap().to_vec(),
            hex(MAC_6)
        );
        assert_eq!(
            sign_hmac_sha256(&KEY, INPUT_7).unwrap().to_vec(),
            hex(MAC_7)
        );
        let input = b"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZGEifQ";
        let mac = sign_hmac_sha256(&KEY[..32], input).unwrap();
        assert!(verify_hmac_sha256(&KEY[..32], input, &mac));
        assert!(!verify_hmac_sha256(&KEY[..33], input, &mac));
    }

    #[test]
    fn a_key_shorter_than_32_bytes_signs_nothing() {
        assert_eq!(sign_hmac_sha256(&KEY[..31], INPUT_6), None);
        assert_eq!(sign_hmac_sha256(b"", INPUT_6), None);
    }

    #[test]
    fn a_changed_mac_input_or_key_does_not_verify() {
        let mut mac = hex(MAC_6);
        mac[31] ^= 1;
        assert!(!verify_hmac_sha256(&KEY, INPUT_6, &mac));
        assert!(!verify_hmac_sha256(&KEY, INPUT_7, &hex(MAC_6)));
        assert!(!verify_hmac_sha256(&KEY[1..], INPUT_6, &hex(MAC_6)));
    }

    #[test]
    fn a_short_mac_does_not_verify() {
        let mac = hex(MAC_6);
        assert!(!verify_hmac_sha256(&KEY, INPUT_6, &mac[..16]));
        assert!(!verify_hmac_sha256(&KEY, INPUT_6, &[]));
    }

    #[test]
    fn a_key_shorter_than_32_bytes_never_verifies() {
        // RFC 4231, test case 2: a valid MAC, but with a 4-byte key.
        let mac = hex("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
        assert!(!verify_hmac_sha256(
            b"Jefe",
            b"what do ya want for nothing?",
            &mac
        ));
    }

    #[test]
    fn to_http_passes_valid_response_and_rejects_bad_status_or_headers() {
        use super::{RocList, RocPair, RocResponse, RocStr, StatusCode, to_http};

        let ok = RocResponse {
            body: RocList::from_bytes(b"hello"),
            headers: RocList::from_vec(vec![RocPair {
                first: RocStr::new("x-test"),
                second: RocStr::new("value"),
            }]),
            status: 201,
        };
        let resp = to_http(&ok);
        assert_eq!(resp.status(), StatusCode::CREATED);
        assert_eq!(resp.headers().get("x-test").unwrap(), "value");
        assert_eq!(resp.body(), b"hello");

        for bad_status in [0u16, 99, 1000] {
            let bad = RocResponse {
                body: RocList::from_bytes(b"ok"),
                headers: RocList::empty(),
                status: bad_status,
            };
            let resp = to_http(&bad);
            assert_eq!(
                resp.status(),
                StatusCode::INTERNAL_SERVER_ERROR,
                "status {bad_status}"
            );
            assert_eq!(resp.body(), b"internal error\n");
        }

        let bad_header_value = RocResponse {
            body: RocList::empty(),
            headers: RocList::from_vec(vec![RocPair {
                first: RocStr::new("x-ok"),
                second: RocStr::new("good\r\nSet-Cookie: evil=1"),
            }]),
            status: 200,
        };
        assert_eq!(
            to_http(&bad_header_value).status(),
            StatusCode::INTERNAL_SERVER_ERROR
        );

        let bad_header_name = RocResponse {
            body: RocList::empty(),
            headers: RocList::from_vec(vec![RocPair {
                first: RocStr::new("bad header"),
                second: RocStr::new("value"),
            }]),
            status: 200,
        };
        assert_eq!(
            to_http(&bad_header_name).status(),
            StatusCode::INTERNAL_SERVER_ERROR
        );
    }

    #[test]
    fn limits_parse_from_capabilities_json() {
        use super::Limits;
        use std::time::Duration;

        let none =
            Limits::from_capabilities_json(r#"{"platform":"server","capabilities":{},"uses":{}}"#)
                .unwrap();
        assert_eq!(none, Limits::default());

        let parsed = Limits::from_capabilities_json(
            r#"{
              "platform": "server",
              "capabilities": {},
              "limits": {
                "memory": "128Mi",
                "request-memory": "32Mi",
                "request-timeout": "5s",
                "request-body": "1Mi"
              },
              "uses": {}
            }"#,
        )
        .unwrap();
        assert_eq!(parsed.memory, Some(128 * 1024 * 1024));
        assert_eq!(parsed.request_memory, Some(32 * 1024 * 1024));
        assert_eq!(parsed.request_timeout, Some(Duration::from_secs(5)));
        assert_eq!(parsed.request_body, Some(1024 * 1024));

        // The wiring's build.rs writes `{}` when an app has no capabilities.json yet.
        assert_eq!(
            Limits::from_capabilities_json("{}").unwrap(),
            Limits::default()
        );
        assert!(Limits::from_capabilities_json(r#"{"limits":{"unknown":"1s"}}"#).is_err());
        assert!(Limits::from_capabilities_json(r#"{"limits":{"memory":"128MB"}}"#).is_err());
        assert!(Limits::from_capabilities_json(r#"{"limits":{"request-timeout":"5h"}}"#).is_err());
        assert!(Limits::from_capabilities_json(r#"{"limits":{"request-timeout":"0ms"}}"#).is_err());
        assert!(Limits::from_capabilities_json(r#"{"limits":{"request-timeout":"0s"}}"#).is_err());
        assert!(Limits::from_capabilities_json(r#"{"limits":{"request-timeout":"0m"}}"#).is_err());
    }

    #[test]
    fn gateway_timeout_answers_504() {
        use super::{StatusCode, gateway_timeout, header};

        let resp = gateway_timeout();
        assert_eq!(resp.status(), StatusCode::GATEWAY_TIMEOUT);
        assert_eq!(resp.body(), b"request timed out\n");
        assert_eq!(
            resp.headers().get(header::CONTENT_TYPE).unwrap(),
            "text/plain; charset=utf-8"
        );
    }

    #[test]
    fn request_body_limit_rejects_oversized_payload_with_413() {
        use super::{Limits, StatusCode, check_request_body};

        assert!(check_request_body(Limits::default(), 10_000).is_none());

        let limits = Limits {
            request_body: Some(128),
            ..Limits::default()
        };
        assert!(check_request_body(limits, 128).is_none());
        let resp = check_request_body(limits, 129).expect("should reject");
        assert_eq!(resp.status(), StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(resp.body(), b"payload too large\n");
    }

    #[test]
    fn stack_setup_and_overflow_traps_answer_500_and_log_one_error() {
        use std::sync::{Arc, Mutex};
        use tracing::field::{Field, Visit};
        use tracing::span::{Attributes, Id, Record};
        use tracing::{Event, Level, Metadata, Subscriber};

        use super::{Duration, StatusCode, Trap, trap_response};

        struct Capture(Arc<Mutex<Vec<(Level, String)>>>);
        struct Msg(String);
        impl Visit for Msg {
            fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
                if field.name() == "message" {
                    self.0 = format!("{value:?}");
                }
            }
        }
        impl Subscriber for Capture {
            fn enabled(&self, _: &Metadata<'_>) -> bool {
                true
            }
            fn new_span(&self, _: &Attributes<'_>) -> Id {
                Id::from_u64(1)
            }
            fn record(&self, _: &Id, _: &Record<'_>) {}
            fn record_follows_from(&self, _: &Id, _: &Id) {}
            fn event(&self, event: &Event<'_>) {
                let mut msg = Msg(String::new());
                event.record(&mut msg);
                self.0
                    .lock()
                    .unwrap()
                    .push((*event.metadata().level(), msg.0));
            }
            fn enter(&self, _: &Id) {}
            fn exit(&self, _: &Id) {}
        }

        let events = Arc::new(Mutex::new(Vec::new()));
        let subscriber = Capture(Arc::clone(&events));
        tracing::subscriber::with_default(subscriber, || {
            let setup = trap_response(
                "GET",
                "/health",
                Duration::from_millis(1),
                Trap::StackSetup("no request stack slot available for worker thread"),
            );
            assert_eq!(setup.status(), StatusCode::INTERNAL_SERVER_ERROR);
            assert_eq!(setup.body(), b"internal error\n");

            let overflow = trap_response(
                "POST",
                "/recurse",
                Duration::from_millis(2),
                Trap::StackOverflow,
            );
            assert_eq!(overflow.status(), StatusCode::INTERNAL_SERVER_ERROR);
            assert_eq!(overflow.body(), b"internal error\n");
        });

        let logged = events.lock().unwrap();
        assert_eq!(
            logged.len(),
            2,
            "expected one error log per trap: {logged:?}"
        );
        assert_eq!(logged[0].0, Level::ERROR);
        assert!(logged[0].1.contains("no request stack slot available"));
        assert_eq!(logged[1].0, Level::ERROR);
        assert!(logged[1].1.contains("overflowed its stack"));
    }
}

#[cfg(test)]
mod hosted_guard_tests {
    /// Every hosted function holds `ambit_roc_abi::request::hosted()` for its whole body: a trap
    /// must never jump over a hosted function's frame (ADR 0009). The runtime functions
    /// (`roc_alloc`, `roc_crashed`, ...) are not hosted functions.
    #[test]
    fn every_hosted_function_holds_the_hosted_guard() {
        const RUNTIME: &[&str] = &[
            "roc_alloc",
            "roc_dealloc",
            "roc_realloc",
            "roc_dbg",
            "roc_expect_failed",
            "roc_crashed",
        ];
        for (file, source) in [
            ("lib.rs", include_str!("lib.rs")),
            ("sim.rs", include_str!("sim.rs")),
        ] {
            let mut rest = source;
            while let Some(at) = rest.find("extern \"C\" fn roc_") {
                let after = &rest[at + "extern \"C\" fn ".len()..];
                let name: String = after
                    .chars()
                    .take_while(|c| c.is_alphanumeric() || *c == '_')
                    .collect();
                let body = &after[after.find('{').unwrap() + 1..];
                let first = body.trim_start().lines().next().unwrap_or("");
                if !RUNTIME.contains(&name.as_str()) {
                    assert_eq!(
                        first, "let _hosted = ambit_roc_abi::request::hosted();",
                        "{file}: {name} must start with the hosted guard"
                    );
                }
                rest = body;
            }
        }
    }

    /// Every `roc_*` C ABI entry point in the server host (runtime hooks and hosted effects
    /// alike) must appear in `HOST_ENTRY_SYMBOLS` and export its Rust implementation under
    /// `__ambit_roc_host_<name>` on Linux so Roc always enters through the disarming assembly shim
    /// (ADR 0011).
    #[test]
    fn every_roc_entry_point_is_shimmed() {
        use std::collections::BTreeSet;

        let needle = concat!("extern \"C\" fn ", "roc_");
        let mut found = BTreeSet::new();
        for (file, source) in [
            ("lib.rs", include_str!("lib.rs")),
            ("sim.rs", include_str!("sim.rs")),
        ] {
            let mut rest = source;
            while let Some(at) = rest.find(needle) {
                let prefix = &rest[..at];
                let after = &rest[at + "extern \"C\" fn ".len()..];
                let name: String = after
                    .chars()
                    .take_while(|c| c.is_alphanumeric() || *c == '_')
                    .collect();
                if name == "roc_" {
                    rest = after;
                    continue;
                }
                let want_attr = format!("unsafe(export_name = \"__ambit_roc_host_{name}\")");
                let recent = &prefix[prefix.len().saturating_sub(320)..];
                assert!(
                    recent.contains(&want_attr),
                    "{file}: {name} must export `{want_attr}` on Linux behind an assembly shim"
                );
                assert!(found.insert(name.clone()), "duplicate entry point {name}");
                rest = &after[after.find('{').unwrap() + 1..];
            }
        }
        let shimmed: BTreeSet<String> = super::host_entry_symbols()
            .iter()
            .map(|s| (*s).to_owned())
            .collect();
        assert_eq!(
            shimmed.len(),
            super::host_entry_symbols().len(),
            "HOST_ENTRY_SYMBOLS contains duplicates"
        );
        assert_eq!(
            found, shimmed,
            "every roc_* entry point must match HOST_ENTRY_SYMBOLS 1-to-1"
        );
    }
}
