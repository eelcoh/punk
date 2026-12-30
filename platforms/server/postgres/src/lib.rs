//! A Postgres database for punk's server platform: a pool of connections that is a
//! [`punk_server::Database`]. The wiring of an app makes one and hands it to the app with
//! [`punk_server::App::with_database`]; the app never sees the connection string.
//!
//! - Each query takes a connection from the pool (it opens one when none is free and there are
//!   fewer than `max`), runs, and gives it back. A broken connection is dropped, and the next
//!   query opens a new one, so the app recovers by itself when the database comes back.
//! - The SQL is prepared once per connection and kept, so each query is one round trip. The SQL
//!   comes from the program (punk rule P301), so there are only as many statements as the
//!   program has.
//! - Each parameter gets the type the statement wants (an `Int` for an `int4` column is sent as
//!   an `int4`); each column is read as bool, int, float or text. Any other type is an error that
//!   says how to convert it in the SQL.
//! - Row-level security holds: the pool refuses a role that skips it (a superuser, or a role
//!   with `BYPASSRLS`), so the app runs as a role that the tables' policies apply to. The tables
//!   and their policies are made by [`Owner`], with a role of its own.
//! - `Db.runAs! user query` runs the query in a transaction whose settings (`punk.user_id`) say
//!   who the user is; the policies read them. They end with the transaction, so the next query
//!   on the connection is nobody's again.
//! - [`Owner::migrate`] applies the versions of a `schema.sql` that the database doesn't have
//!   yet, and refuses one that changed after it was applied.
//! - TLS with rustls, as the connection string's `sslmode` says, and required for any
//!   database that isn't on this machine; the server's certificate is always checked (see
//!   [`tls`] for the details).

use std::collections::HashMap;
use std::error::Error;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

#[cfg(not(target_os = "hermit"))]
use ambit_lockdown::{Grant, Grants};
use bytes::BytesMut;
#[cfg(not(target_os = "hermit"))]
use postgres::config::Host;
use postgres::fallible_iterator::FallibleIterator;
use postgres::types::{IsNull, ToSql, Type, to_sql_checked};
use postgres::{Client, Statement};
use tokio_postgres_rustls::MakeRustlsConnect;

/// A connection string, read with `str::parse` and changed with its setters.
pub use postgres::Config;
use punk_server::{Database, DbError, QuerySql, Rows, Transaction, Value};

pub mod query_ir;
pub mod tls;

/// How many prepared statements a connection keeps; past that it starts again.
const STATEMENTS: usize = 256;

/// Default maximum time a single SQL statement may run on a pooled connection.
const DEFAULT_STATEMENT_TIMEOUT: Duration = Duration::from_secs(30);

/// A pool of connections to one Postgres database.
#[derive(Clone)]
pub struct Postgres {
    pool: Arc<Pool>,
}

struct Pool {
    metrics: punk_server::pool_metrics::PoolMetrics,
    config: postgres::Config,
    tls: MakeRustlsConnect,
    max: usize,
    wait: Duration,
    statement_timeout: Option<Duration>,
    state: Mutex<State>,
    freed: Condvar,
}

struct State {
    idle: Vec<Connection>,
    open: usize,
}

struct Connection {
    client: Client,
    statements: HashMap<String, Statement>,
}

#[cfg(test)]
mod pool_metrics_tests;

/// Optional base64-encoded PEM values for Postgres mutual TLS.
#[derive(Clone, Copy, Default)]
pub struct ClientIdentity<'a> {
    pub certificate: Option<&'a str>,
    pub private_key: Option<&'a str>,
}

impl Postgres {
    /// A pool for the database at `url` (`postgres://user:password@localhost/db`, or
    /// `host=localhost user=app dbname=links`), with at most `max` connections. It connects when
    /// the first query comes, so it can be made while the database is still starting. TLS as
    /// [`tls`] says: `sslmode` and `sslrootcert` in `url`.
    pub fn new(url: &str, max: usize) -> Result<Self, DbError> {
        Self::new_with_ca(url, max, None)
    }

    /// Like [`Postgres::new`], with an optional base64-encoded PEM CA bundle (`DATABASE_CA`) that
    /// replaces the bundled trust roots. Setting both `sslrootcert` in `url` and `ca_b64` is an
    /// error.
    pub fn new_with_ca(url: &str, max: usize, ca_b64: Option<&str>) -> Result<Self, DbError> {
        let settings = tls::settings_with_ca(url, ca_b64)?;
        Ok(Self::with_tls(settings.config, settings.tls, max))
    }

    /// Configures client TLS authentication alongside the optional custom root CA.
    pub fn new_with_client_identity(
        url: &str,
        max: usize,
        ca_b64: Option<&str>,
        identity: ClientIdentity<'_>,
    ) -> Result<Self, DbError> {
        let settings = tls::settings_with_ca_and_identity(url, ca_b64, identity)?;
        Ok(Self::with_tls(settings.config, settings.tls, max))
    }

    /// Like [`Postgres::new`], with optional plain PEM CA certificate(s) (for example embedded in
    /// a Hermit unikernel image at build time) that replace the bundled trust roots. Setting both
    /// `sslrootcert` in `url` and `ca_pem` is an error.
    pub fn new_with_ca_pem(url: &str, max: usize, ca_pem: Option<&[u8]>) -> Result<Self, DbError> {
        let settings = tls::settings_with_ca_pem(url, ca_pem)?;
        Ok(Self::with_tls(settings.config, settings.tls, max))
    }

    /// Like [`Postgres::new_with_ca_pem`], with a client identity: base64 PEM, as a Hermit
    /// image gets it from its secret bundle.
    pub fn new_with_ca_pem_and_identity(
        url: &str,
        max: usize,
        ca_pem: Option<&[u8]>,
        identity: ClientIdentity<'_>,
    ) -> Result<Self, DbError> {
        let settings = tls::settings_with_ca_pem_and_identity(url, ca_pem, identity)?;
        Ok(Self::with_tls(settings.config, settings.tls, max))
    }

    /// The same, for a connection string that [`postgres::Config`] already holds (to change its
    /// user, for instance), with its `ssl_mode` and the certificate authorities of Mozilla's list.
    pub fn from_config(config: postgres::Config, max: usize) -> Self {
        let tls = tls::connector(None).expect("Mozilla's certificate authorities");
        Self::with_tls(config, tls, max)
    }

    fn with_tls(mut config: postgres::Config, tls: MakeRustlsConnect, max: usize) -> Self {
        if config.get_connect_timeout().is_none() {
            config.connect_timeout(Duration::from_secs(5));
        }
        // Hermit's kernel has no TCP keepalive: asking for it fails the connection.
        #[cfg(target_os = "hermit")]
        config.keepalives(false);
        // Keep an explicit `statement_timeout` from the connection string's `options`.
        let statement_timeout = if config
            .get_options()
            .is_some_and(|o| o.contains("statement_timeout"))
        {
            None
        } else {
            Some(DEFAULT_STATEMENT_TIMEOUT)
        };
        Self {
            pool: Arc::new(Pool {
                metrics: punk_server::pool_metrics::PoolMetrics::capture(),
                config,
                tls,
                max: max.max(1),
                wait: Duration::from_secs(5),
                statement_timeout,
                state: Mutex::new(State {
                    idle: Vec::new(),
                    open: 0,
                }),
                freed: Condvar::new(),
            }),
        }
    }

    /// Sets how long a single SQL statement may run on each connection before Postgres cancels it
    /// (SQLSTATE `57014`). Defaults to 30 seconds unless the connection string's `options`
    /// already set `statement_timeout`. Pass `None` to leave Postgres's own setting untouched.
    pub fn with_statement_timeout(self, timeout: Option<Duration>) -> Self {
        Self {
            pool: Arc::new(Pool {
                metrics: self.pool.metrics.clone(),
                config: self.pool.config.clone(),
                tls: self.pool.tls.clone(),
                max: self.pool.max,
                wait: self.pool.wait,
                statement_timeout: timeout,
                state: Mutex::new(State {
                    idle: Vec::new(),
                    open: 0,
                }),
                freed: Condvar::new(),
            }),
        }
    }

    /// The role the pool connects as: the user of the connection string.
    pub fn user(&self) -> Option<&str> {
        self.pool.config.get_user()
    }

    /// Runs SQL that isn't the app's, as the app's role: setting up a test, for instance.
    /// Several statements, separated by `;`, without parameters.
    pub fn batch(&self, sql: &str) -> Result<(), DbError> {
        let mut conn = self.pool.take()?;
        let result = conn.client.batch_execute(sql).map_err(db_error);
        self.pool.give_back(conn);
        result
    }
}

impl Pool {
    fn take(&self) -> Result<Connection, DbError> {
        let _checkout = self.metrics.postgres_wait();
        let req_remaining = punk_server::remaining_timeout();
        if req_remaining == Some(Duration::ZERO) {
            punk_server::mark_request_timeout();
            return Err(DbError::new("57014", "request timed out"));
        }
        let wait = req_remaining.map_or(self.wait, |r| self.wait.min(r));
        let deadline = Instant::now() + wait;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(conn) = state.idle.pop() {
                return Ok(conn);
            }
            if state.open < self.max {
                let conn_remaining = punk_server::remaining_timeout();
                if conn_remaining == Some(Duration::ZERO) {
                    punk_server::mark_request_timeout();
                    return Err(DbError::new("57014", "request timed out"));
                }
                state.open += 1;
                drop(state);
                let mut config_override = None;
                if let Some(rem) = conn_remaining {
                    let capped = rem.max(Duration::from_millis(1));
                    if self
                        .config
                        .get_connect_timeout()
                        .is_none_or(|t| capped < *t)
                    {
                        let mut cfg = self.config.clone();
                        cfg.connect_timeout(capped);
                        config_override = Some(cfg);
                    }
                }
                let config = config_override.as_ref().unwrap_or(&self.config);
                return match config
                    .connect(self.tls.clone())
                    .map_err(db_error)
                    .and_then(|client| checked(client, self.statement_timeout))
                {
                    Ok(client) => Ok(Connection {
                        client,
                        statements: HashMap::new(),
                    }),
                    Err(e) => {
                        self.closed();
                        Err(e)
                    }
                };
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                if punk_server::remaining_timeout() == Some(Duration::ZERO) {
                    punk_server::mark_request_timeout();
                    return Err(DbError::new("57014", "request timed out"));
                }
                return Err(DbError::new(
                    "53300",
                    format!("all {} connections to the database are busy", self.max),
                ));
            }
            state = self
                .freed
                .wait_timeout(state, left)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
    }

    fn give_back(&self, conn: Connection) {
        if conn.client.is_closed() {
            drop(conn);
            self.closed();
            return;
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.idle.push(conn);
        drop(state);
        self.freed.notify_one();
    }

    /// A connection went away: there is room for a new one.
    fn closed(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.open -= 1;
        drop(state);
        self.freed.notify_one();
    }
}

impl Database for Postgres {
    fn validate_capabilities(&self, json: &str) -> Result<(), DbError> {
        render_query_ir(json).map(|_| ())
    }

    fn render_manifest_queries(&self, json: &str) -> Result<QuerySql, DbError> {
        Ok(render_query_ir(json)?.into_iter().collect())
    }

    fn run(&self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
        self.run_as(&[], sql, params)
    }

    fn run_as(
        &self,
        settings: &[(String, String)],
        sql: &str,
        params: &[Value],
    ) -> Result<Rows, DbError> {
        // When a per-request deadline is meaningfully tighter than the connection's session
        // statement_timeout, wrap even standalone queries in a short transaction so SET LOCAL
        // statement_timeout is automatically restored by Postgres when the transaction ends
        // (ADR 0010).
        let needs_local = punk_server::remaining_timeout()
            .is_some_and(|rem| needs_local_timeout(rem, self.pool.statement_timeout));
        if settings.is_empty() && !needs_local {
            let mut conn = self.pool.take()?;
            let result = run(&mut conn, sql, params);
            self.pool.give_back(conn);
            return result;
        }
        let mut tx = self.begin(settings)?;
        let rows = tx.run(sql, params)?;
        tx.commit()?;
        Ok(rows)
    }

    fn begin(&self, settings: &[(String, String)]) -> Result<Box<dyn Transaction>, DbError> {
        for (name, _) in settings {
            if !name.starts_with("punk.") {
                return Err(DbError::new(
                    "42602",
                    format!("the setting {name:?} isn't one of punk's"),
                ));
            }
        }
        let conn = self.pool.take()?;
        // From here on the transaction gives the connection back, also when it fails.
        let mut tx = PgTransaction {
            pool: Arc::clone(&self.pool),
            conn: Some(conn),
            last_local_timeout_ms: None,
        };
        let conn = tx.conn.as_mut().expect("just set");
        let initial_local_ms = match punk_server::remaining_timeout() {
            Some(rem) if rem.is_zero() => {
                punk_server::mark_request_timeout();
                return Err(DbError::new("57014", "request timed out"));
            }
            Some(rem) if needs_local_timeout(rem, self.pool.statement_timeout) => {
                let cap = self.pool.statement_timeout.map_or(rem, |t| t.min(rem));
                Some(statement_timeout_ms(cap))
            }
            _ => None,
        };
        if let Some(ms) = initial_local_ms {
            // Send BEGIN and SET LOCAL in one round trip (directly on the connection, never as app SQL / P303).
            conn.client
                .batch_execute(&format!("BEGIN; SET LOCAL statement_timeout = {ms}"))
                .map_err(db_error)?;
            tx.last_local_timeout_ms = Some(ms);
        } else {
            conn.client.batch_execute("BEGIN").map_err(db_error)?;
        }
        for (name, value) in settings {
            conn.client
                .execute(
                    "SELECT set_config($1, $2, true)",
                    &[&name.as_str(), &value.as_str()],
                )
                .map_err(db_error)?;
        }
        Ok(Box::new(tx))
    }
}

/// True when `remaining` is meaningfully tighter than the connection's session
/// `statement_timeout`, so a standalone query should wrap in a short transaction with `SET LOCAL`.
/// Skipping wrapping within 5% (capped at 250 ms) avoids three extra round trips for fresh
/// requests under the default 30 s request-timeout and 30 s pool `statement_timeout`.
fn needs_local_timeout(remaining: Duration, pool_timeout: Option<Duration>) -> bool {
    match pool_timeout {
        None => true,
        Some(pool) => {
            let slack = (pool / 20).min(Duration::from_millis(250));
            remaining.saturating_add(slack) < pool
        }
    }
}

/// A transaction on a connection of the pool, with the settings it began with, which end with
/// it. Dropped without a commit, it rolls back; either way the connection goes back to the pool.
struct PgTransaction {
    pool: Arc<Pool>,
    conn: Option<Connection>,
    last_local_timeout_ms: Option<u64>,
}

impl Transaction for PgTransaction {
    fn run(&mut self, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
        match self.conn.as_mut() {
            Some(conn) => {
                let mut capped_by_request = false;
                if let Some(rem) = punk_server::remaining_timeout() {
                    if rem.is_zero() {
                        punk_server::mark_request_timeout();
                        return Err(DbError::new("57014", "request timed out"));
                    }
                    let cap = self.pool.statement_timeout.map_or(rem, |t| t.min(rem));
                    if self.pool.statement_timeout.is_none_or(|t| rem < t) {
                        capped_by_request = true;
                        let ms = statement_timeout_ms(cap);
                        if self.last_local_timeout_ms.is_none_or(|prev| ms < prev) {
                            // Issued directly on the connection by the host, never as app SQL (P303).
                            conn.client
                                .batch_execute(&format!("SET LOCAL statement_timeout = {ms}"))
                                .map_err(db_error)?;
                            self.last_local_timeout_ms = Some(ms);
                        }
                    }
                }
                let result = run(conn, sql, params);
                if let Err(ref err) = result
                    && capped_by_request
                    && err.code == "57014"
                {
                    punk_server::mark_request_timeout();
                }
                result
            }
            None => Err(DbError::new("25000", "the transaction has ended")),
        }
    }

    fn commit(mut self: Box<Self>) -> Result<(), DbError> {
        if punk_server::remaining_timeout() == Some(Duration::ZERO) {
            punk_server::mark_request_timeout();
            return Err(DbError::new("57014", "request timed out"));
        }
        let Some(mut conn) = self.conn.take() else {
            return Err(DbError::new("25000", "the transaction has ended"));
        };
        let result = conn.client.batch_execute("COMMIT").map_err(db_error);
        if result.is_err() && !conn.client.is_closed() {
            let _ = conn.client.batch_execute("ROLLBACK");
        }
        self.pool.give_back(conn);
        result
    }
}

impl Drop for PgTransaction {
    fn drop(&mut self) {
        if let Some(mut conn) = self.conn.take() {
            if !conn.client.is_closed() {
                // A failed ROLLBACK leaves the connection broken: it is dropped when given back.
                if conn.client.batch_execute("ROLLBACK").is_err() {
                    drop(conn);
                    self.pool.closed();
                    return;
                }
            }
            self.pool.give_back(conn);
        }
    }
}

/// Converts a statement timeout into milliseconds for Postgres (`SET statement_timeout`),
/// rounding non-zero durations up to the next millisecond so sub-millisecond remainders do not
/// truncate to zero (which would disable the timeout) or fire early.
fn statement_timeout_ms(timeout: Duration) -> u64 {
    if timeout.is_zero() {
        return 0;
    }
    let ms = timeout.as_nanos().div_ceil(1_000_000).max(1);
    ms.min(i32::MAX as u128) as u64
}

/// A new connection, if its role keeps to row-level security: a superuser and a role with
/// `BYPASSRLS` see every row, whatever the policies say. Applies the pool's statement timeout.
fn checked(mut client: Client, statement_timeout: Option<Duration>) -> Result<Client, DbError> {
    let row = client
        .query_one(
            "SELECT rolname::text, rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = current_user",
            &[],
        )
        .map_err(db_error)?;
    let role: String = row.get(0);
    let bypasses: bool = row.get(1);
    if bypasses {
        return Err(DbError::new(
            "42501",
            format!(
                "the app connects as the role {role:?}, which skips row-level security (it is a superuser or has BYPASSRLS); give the app a role of its own, and make the tables with `Owner`"
            ),
        ));
    }
    if let Some(timeout) = statement_timeout {
        client
            .batch_execute(&format!(
                "SET statement_timeout = {}",
                statement_timeout_ms(timeout)
            ))
            .map_err(db_error)?;
    }
    Ok(client)
}

/// The owner of the app's tables: a connection with a role that may make tables and policies,
/// for the wiring, not for the app. It applies the schema punk made (`punk check --schema`) and
/// lets the app's role use the tables; the policies say which rows.
pub struct Owner {
    // `None` only while it is dropped.
    client: Option<Mutex<Client>>,
}

/// How long dropping an [`Owner`] waits for the server to close its connection.
const OWNER_CLOSE_WAIT: Duration = Duration::from_secs(5);

impl Drop for Owner {
    /// Closes the connection, but waits at most [`OWNER_CLOSE_WAIT`] for it. `postgres` closes a
    /// client by writing Terminate, flushing and shutting the socket down, with no limit on any
    /// of them. On Hermit a startup has stopped right there, after the last migration, with the
    /// server's session already gone (#411), so the app never listened. Past the limit the close
    /// goes on in a thread of its own and startup carries on.
    fn drop(&mut self) {
        let Some(client) = self.client.take() else {
            return;
        };
        if !within(OWNER_CLOSE_WAIT, move || drop(client)) {
            tracing::warn!(
                "the owner connection did not close within {} s; going on without waiting",
                OWNER_CLOSE_WAIT.as_secs()
            );
        }
    }
}

/// Runs `work` in a thread of its own and waits at most `wait` for it: whether it finished. A
/// thread that can't be started counts as not finished, and `work` is then not run.
fn within(wait: Duration, work: impl FnOnce() + Send + 'static) -> bool {
    let (done, finished) = std::sync::mpsc::channel();
    let started = std::thread::Builder::new()
        .name("owner-close".into())
        .spawn(move || {
            work();
            let _ = done.send(());
        });
    started.is_ok() && finished.recv_timeout(wait).is_ok()
}

impl Owner {
    /// Connects to the database at `url`, with TLS as for [`Postgres::new`].
    pub fn connect(url: &str) -> Result<Self, DbError> {
        Self::connect_with_ca(url, None)
    }

    /// Connects as the tables' owner with an optional base64-encoded PEM CA bundle (`DATABASE_CA`)
    /// that replaces the bundled trust roots. Setting both `sslrootcert` in `url` and `ca_b64` is
    /// an error.
    pub fn connect_with_ca(url: &str, ca_b64: Option<&str>) -> Result<Self, DbError> {
        Self::connect_settings(tls::settings_with_ca(url, ca_b64)?)
    }

    /// Configures client TLS authentication alongside the optional custom root CA.
    pub fn connect_with_client_identity(
        url: &str,
        ca_b64: Option<&str>,
        identity: ClientIdentity<'_>,
    ) -> Result<Self, DbError> {
        Self::connect_settings(tls::settings_with_ca_and_identity(url, ca_b64, identity)?)
    }

    /// Connects as the tables' owner with optional plain PEM CA certificate(s) (for example
    /// embedded in a Hermit unikernel image at build time) that replace the bundled trust roots.
    /// Setting both `sslrootcert` in `url` and `ca_pem` is an error.
    pub fn connect_with_ca_pem(url: &str, ca_pem: Option<&[u8]>) -> Result<Self, DbError> {
        Self::connect_settings(tls::settings_with_ca_pem(url, ca_pem)?)
    }

    /// Like [`Owner::connect_with_ca_pem`], with a client identity: base64 PEM, as a Hermit
    /// image gets it from its secret bundle.
    pub fn connect_with_ca_pem_and_identity(
        url: &str,
        ca_pem: Option<&[u8]>,
        identity: ClientIdentity<'_>,
    ) -> Result<Self, DbError> {
        Self::connect_settings(tls::settings_with_ca_pem_and_identity(
            url, ca_pem, identity,
        )?)
    }

    fn connect_settings(tls::Settings { mut config, tls }: tls::Settings) -> Result<Self, DbError> {
        if config.get_connect_timeout().is_none() {
            config.connect_timeout(Duration::from_secs(5));
        }
        // Hermit's kernel has no TCP keepalive: asking for it fails the connection.
        #[cfg(target_os = "hermit")]
        config.keepalives(false);
        let client = config.connect(tls).map_err(db_error)?;
        Ok(Self {
            client: Some(Mutex::new(client)),
        })
    }

    fn client(&self) -> std::sync::MutexGuard<'_, Client> {
        self.client
            .as_ref()
            .expect("the owner connection is open until the Owner is dropped")
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    /// Runs SQL without parameters: the schema, or anything else the wiring sets up.
    pub fn batch(&self, sql: &str) -> Result<(), DbError> {
        let mut client = self.client();
        client.batch_execute(sql).map_err(db_error)
    }

    /// Brings the database up to the last version of `schema` (the `schema.sql` that
    /// `punk check --schema` makes): applies each version the database doesn't have yet, in
    /// order, each in a transaction of its own, and records it in the table `punk_schema`. A
    /// version that was applied before but reads differently now is an error: the database
    /// would not hold what the program declares. A database with a newer version is also an
    /// error. Gives the versions it applied.
    pub fn migrate(&self, schema: &str) -> Result<Vec<u32>, DbError> {
        let versions = versions(schema)?;
        let expected = versions.last().map_or(0, |&(version, _)| version);
        let mut client = self.client();
        let mut setup = migration_transaction(&mut client)?;
        setup
            .batch_execute(
                "CREATE TABLE IF NOT EXISTS punk_schema (
                     version integer PRIMARY KEY,
                     sha256 text NOT NULL,
                     applied_at timestamptz NOT NULL DEFAULT now()
                 )",
            )
            .map_err(db_error)?;
        refuse_newer_schema(&mut setup, expected)?;
        setup.commit().map_err(db_error)?;
        let mut applied = Vec::new();
        for (version, sql) in versions {
            let mut tx = migration_transaction(&mut client)?;
            // Another server may have applied more versions since setup.
            refuse_newer_schema(&mut tx, expected)?;
            let row = tx
                .query_opt(
                    "SELECT sha256 = encode(sha256(convert_to($2, 'UTF8')), 'hex') FROM punk_schema WHERE version = $1",
                    &[&(version as i32), &sql],
                )
                .map_err(db_error)?;
            match row {
                Some(row) if row.get::<_, bool>(0) => continue,
                Some(_) => {
                    return Err(DbError::new(
                        "P0405",
                        format!(
                            "version {version} of the schema was applied to this database, but schema.sql has another version {version} now; a version can't change once it has been applied: undo the change, and change the tables in the program instead"
                        ),
                    ));
                }
                None => {}
            }
            tx.batch_execute(sql).map_err(|e| {
                let e = db_error(e);
                DbError::new(
                    e.code,
                    format!("version {version} of the schema: {}", e.message),
                )
            })?;
            tx.execute(
                "INSERT INTO punk_schema (version, sha256) VALUES ($1, encode(sha256(convert_to($2, 'UTF8')), 'hex'))",
                &[&(version as i32), &sql],
            )
            .map_err(db_error)?;
            tx.commit().map_err(db_error)?;
            applied.push(version);
        }
        Ok(applied)
    }

    /// Lets `role` read and change the tables of the current schema, now and the ones made later,
    /// as far as their policies allow.
    pub fn grant(&self, role: &str) -> Result<(), DbError> {
        let role = quote_ident(role);
        let schema = self.schema()?;
        self.batch(&format!(
            "GRANT USAGE ON SCHEMA {schema} TO {role};
             GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA {schema} TO {role};
             ALTER DEFAULT PRIVILEGES IN SCHEMA {schema} GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO {role};"
        ))
    }

    /// Lets `role` perform only the per-table operations listed under `"capabilities"."postgres"`
    /// in `capabilities.json` (written by `punk check --schema`), revoking any broader table
    /// privileges on the current schema first, also the default ones [`Owner::grant`] gives to
    /// tables made later. It takes the place of `grant`, and goes after [`Owner::migrate`]: a
    /// table made after it is one the role can't touch. An `update` or `delete` also gives
    /// `SELECT`, which Postgres wants for the columns of a `WHERE`.
    pub fn grant_from_capabilities(
        &self,
        role: &str,
        capabilities_json: &str,
    ) -> Result<(), DbError> {
        let schema = self.schema()?;
        let sql = grant_sql_from_capabilities(&schema, role, capabilities_json)?;
        self.batch(&sql)
    }

    fn schema(&self) -> Result<String, DbError> {
        let mut client = self.client();
        let row = client
            .query_one("SELECT current_schema()::text", &[])
            .map_err(db_error)?;
        Ok(quote_ident(&row.get::<_, String>(0)))
    }
}

/// Builds the `GRANT`/`REVOKE` SQL for `role` on `schema` (already quoted) from the
/// `"capabilities"."postgres"` map in `capabilities.json`. Refuses an empty or hand-rolled JSON
/// without a non-empty `"platform"` string (such as `{}` written by `build.rs` when
/// `capabilities.json` is missing), so a missing manifest fails loudly instead of silently
/// revoking every table privilege.
fn grant_sql_from_capabilities(
    schema: &str,
    role: &str,
    capabilities_json: &str,
) -> Result<String, DbError> {
    let doc = punk_server::capabilities::Json::parse(capabilities_json)
        .map_err(|e| DbError::new("P0502", e))?;
    match doc.get("platform") {
        Some(punk_server::capabilities::Json::String(p)) if !p.is_empty() => {}
        _ => {
            return Err(DbError::new(
                "P0502",
                "capabilities.json is missing or empty (no \"platform\"): run `punk check --schema` before building the server",
            ));
        }
    }
    render_query_ir(capabilities_json)?;
    let tables = punk_server::capabilities::postgres_tables(capabilities_json)
        .map_err(|e| DbError::new("P0502", e))?;
    let role = quote_ident(role);
    let mut sql = format!(
        "GRANT USAGE ON SCHEMA {schema} TO {role};\n\
         REVOKE SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA {schema} FROM {role};\n\
         ALTER DEFAULT PRIVILEGES IN SCHEMA {schema} REVOKE SELECT, INSERT, UPDATE, DELETE ON TABLES FROM {role};\n"
    );
    for (table, ops) in tables {
        if ops.is_empty() {
            continue;
        }
        let mut privs = Vec::with_capacity(ops.len());
        for op in ops {
            let p = match op.as_str() {
                "read" => "SELECT",
                "insert" => "INSERT",
                "update" => "UPDATE",
                "delete" => "DELETE",
                other => {
                    return Err(DbError::new(
                        "P0502",
                        format!(
                            "capabilities.json has unknown postgres operation {other:?} on table {table:?}"
                        ),
                    ));
                }
            };
            if !privs.contains(&p) {
                privs.push(p);
            }
        }
        // Postgres wants SELECT on the columns an UPDATE or DELETE reads in its WHERE, (and in
        // RETURNING): without it a filtered update or delete fails with 42501 at run time.
        if (privs.contains(&"UPDATE") || privs.contains(&"DELETE")) && !privs.contains(&"SELECT") {
            privs.insert(0, "SELECT");
        }
        sql.push_str(&format!(
            "GRANT {} ON TABLE {schema}.{} TO {role};\n",
            privs.join(", "),
            quote_ident(&table)
        ));
    }
    Ok(sql)
}

fn render_query_ir(json: &str) -> Result<Vec<(String, String)>, DbError> {
    query_ir::render_manifest(json).map_err(|message| DbError::new("P0502", message))
}

/// For tests against a real database: `PUNK_TEST_POSTGRES` is its connection string, as a role
/// that may make schemas and roles (CI's `postgres`).
pub mod testing {
    use super::*;

    /// The role the app connects as in tests: it keeps to row-level security.
    pub const APP_ROLE: &str = "punk_test_app";

    /// Every test schema starts with this, so the requested name never lands in Postgres's
    /// reserved `pg_` namespace (SQLSTATE 42939, #265) and test schemas are easy to spot.
    pub const SCHEMA_PREFIX: &str = "punk_t_";

    /// The schema the testing functions make for the requested name: lowercased, behind
    /// [`SCHEMA_PREFIX`], and within Postgres's 63-byte identifier limit (a longer name keeps its
    /// start and gets a hash of the whole name, so distinct names stay distinct). Panics, naming
    /// the schema, when the name isn't `[a-z_][a-z0-9_]*` after lowercasing.
    pub fn schema_name(requested: &str) -> String {
        const MAX: usize = 63;
        let lower = requested.to_ascii_lowercase();
        let valid = lower
            .chars()
            .next()
            .is_some_and(|c| c == '_' || c.is_ascii_lowercase())
            && lower
                .chars()
                .all(|c| c == '_' || c.is_ascii_lowercase() || c.is_ascii_digit());
        assert!(
            valid,
            "test schema {requested:?}: a schema name must match [a-z_][a-z0-9_]* (after lowercasing)"
        );
        let name = format!("{SCHEMA_PREFIX}{lower}");
        if name.len() <= MAX {
            return name;
        }
        // FNV-1a: stable across Rust versions, unlike the std hasher.
        let hash = lower.bytes().fold(0xcbf2_9ce4_8422_2325u64, |h, b| {
            (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3)
        });
        let hash = format!("_{:08x}", hash as u32);
        format!("{}{hash}", &name[..MAX - hash.len()])
    }

    /// A fresh, empty schema for `schema` ([`schema_name`]) of the test database, with its owner (who has applied
    /// `schema_sql`: migrated when it is a `schema.sql` of punk, else run as it is) and a pool for the app, as [`APP_ROLE`]. `None` when there is no test
    /// database, unless `PUNK_REQUIRE_POSTGRES` is set (as in CI): then it panics.
    pub fn database(schema: &str, schema_sql: &str) -> Option<(Owner, Postgres)> {
        database_inner(schema, schema_sql, None)
    }

    /// Like [`database`], and grants [`APP_ROLE`] only the per-table privileges listed in
    /// `capabilities_json` (`Owner::grant_from_capabilities`) instead of blanket table grants, so
    /// app specs exercise the same least-privilege path as production wiring.
    pub fn database_with_capabilities(
        schema: &str,
        schema_sql: &str,
        capabilities_json: &str,
    ) -> Option<(Owner, Postgres)> {
        database_inner(schema, schema_sql, Some(capabilities_json))
    }

    fn database_inner(
        schema: &str,
        schema_sql: &str,
        capabilities_json: Option<&str>,
    ) -> Option<(Owner, Postgres)> {
        let schema = &schema_name(schema);
        let Ok(url) = std::env::var("PUNK_TEST_POSTGRES") else {
            assert!(
                std::env::var_os("PUNK_REQUIRE_POSTGRES").is_none(),
                "PUNK_REQUIRE_POSTGRES is set, but PUNK_TEST_POSTGRES isn't"
            );
            eprintln!("no PUNK_TEST_POSTGRES: skipping {schema}");
            return None;
        };
        let setup = Owner::connect(&url).unwrap();
        setup
            .batch(&format!(
                "DROP SCHEMA IF EXISTS {schema} CASCADE; CREATE SCHEMA {schema};
                 DO $$ BEGIN
                     CREATE ROLE {APP_ROLE} LOGIN PASSWORD 'punk';
                 EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;
                 END $$;"
            ))
            .unwrap();
        let url = with_search_path(&url, schema);
        let owner = Owner::connect(&url).unwrap();
        if schema_sql.contains("-- punk version ") {
            owner.migrate(schema_sql).unwrap();
        } else {
            owner.batch(schema_sql).unwrap();
        }
        if let Some(caps) = capabilities_json {
            owner.grant_from_capabilities(APP_ROLE, caps).unwrap();
        } else {
            owner.grant(APP_ROLE).unwrap();
        }
        let tls::Settings { mut config, tls } = tls::settings(&url).unwrap();
        // Without a database name, Postgres takes the user's: keep the one of the URL.
        if config.get_dbname().is_none() {
            let dbname = config.get_user().unwrap_or("postgres").to_owned();
            config.dbname(&dbname);
        }
        config.user(APP_ROLE).password("punk");
        Some((owner, Postgres::with_tls(config, tls, 2)))
    }

    /// For the `expect!` tests and simulations of an app (`punk_server::sim::Simulations::tables`):
    /// a fresh, empty schema `schema` of the test database, as [`database`] makes it, with the
    /// owner of its tables, who brings it to a version of `schema_sql` (the app's `schema.sql`)
    /// when the run needs it. `None` when there is no test database, as for [`database`].
    pub fn simulation(schema: &str, schema_sql: &str) -> Option<(Tables, Postgres)> {
        let (owner, db) = database(schema, "")?;
        Some((
            Tables {
                owner,
                schema_sql: schema_sql.to_owned(),
                capabilities_json: None,
                query_sql: None,
            },
            db,
        ))
    }

    /// Like [`simulation`], applying [`Owner::grant_from_capabilities`] once the schema reaches
    /// its latest version (which happens before every app request), so `expect!` tests and
    /// simulations run under the app's exact table privileges.
    pub fn simulation_with_capabilities(
        schema: &str,
        schema_sql: &str,
        capabilities_json: &str,
    ) -> Option<(Tables, Postgres)> {
        let rendered = render_query_ir(capabilities_json)
            .unwrap_or_else(|error| panic!("{}: {}", error.code, error.message));
        let (owner, db) = database(schema, "")?;
        Some((
            Tables {
                owner,
                schema_sql: schema_sql.to_owned(),
                capabilities_json: Some(capabilities_json.to_owned()),
                query_sql: Some(Arc::new(rendered.into_iter().collect())),
            },
            db,
        ))
    }

    /// The tables of a run of [`simulation`], with their owner.
    pub struct Tables {
        owner: Owner,
        schema_sql: String,
        capabilities_json: Option<String>,
        query_sql: Option<Arc<QuerySql>>,
    }

    impl punk_server::sim::Tables for Tables {
        fn query_sql(&self) -> Option<Arc<QuerySql>> {
            self.query_sql.clone()
        }

        fn migrate(&self, version: Option<u32>) -> Result<u32, DbError> {
            let all = versions(&self.schema_sql)?;
            let wanted = version.unwrap_or(all.len() as u32);
            if wanted as usize > all.len() {
                return Err(DbError::new(
                    "P0405",
                    format!(
                        "schema.sql has no version {wanted}: its last is {}",
                        all.len()
                    ),
                ));
            }
            // The versions up to `wanted`, as `punk check --schema` wrote them.
            let end = all
                .get(wanted as usize)
                .map_or(self.schema_sql.len(), |(_, text)| {
                    text.as_ptr() as usize - self.schema_sql.as_ptr() as usize
                });
            self.owner.migrate(&self.schema_sql[..end])?;
            if wanted as usize == all.len()
                && let Some(caps) = &self.capabilities_json
            {
                self.owner.grant_from_capabilities(APP_ROLE, caps)?;
            }
            Ok(wanted)
        }

        fn sql(&self, sql: &str) -> Result<(), DbError> {
            self.owner.batch(sql)
        }
    }

    /// `url` with `schema` as its search path.
    fn with_search_path(url: &str, schema: &str) -> String {
        if url.contains("://") {
            let separator = if url.contains('?') { "&" } else { "?" };
            format!("{url}{separator}options=-c%20search_path%3D{schema}")
        } else {
            format!("{url} options='-c search_path={schema}'")
        }
    }
}

fn migration_transaction(client: &mut Client) -> Result<postgres::Transaction<'_>, DbError> {
    let mut tx = client.transaction().map_err(db_error)?;
    // Two servers starting at once create the ledger and apply each version once.
    tx.batch_execute("SELECT pg_advisory_xact_lock(707275)")
        .map_err(db_error)?;
    Ok(tx)
}

fn refuse_newer_schema(tx: &mut postgres::Transaction<'_>, expected: u32) -> Result<(), DbError> {
    let row = tx
        .query_one("SELECT COALESCE(MAX(version), 0) FROM punk_schema", &[])
        .map_err(db_error)?;
    let actual: i32 = row.get(0);
    if i64::from(actual) > i64::from(expected) {
        return Err(DbError::new(
            "P0405",
            format!(
                "database schema version {actual} is newer than this app's version {expected}; start an app built for version {actual} or recover a database at version {expected} before starting this app"
            ),
        ));
    }
    Ok(())
}

/// The versions of a `schema.sql`: each starts at a line `-- punk version N`, and they count up
/// from 1.
fn versions(schema: &str) -> Result<Vec<(u32, &str)>, DbError> {
    const MARK: &str = "-- punk version ";
    let mut starts = Vec::new();
    let mut offset = 0;
    for line in schema.split_inclusive('\n') {
        if let Some(rest) = line.strip_prefix(MARK) {
            let version: u32 = rest.trim().parse().map_err(|_| {
                DbError::new("P0405", format!("schema.sql has a broken line: {line:?}"))
            })?;
            if version as usize != starts.len() + 1 {
                return Err(DbError::new(
                    "P0405",
                    format!(
                        "schema.sql has version {version} where version {} should be",
                        starts.len() + 1
                    ),
                ));
            }
            starts.push((version, offset));
        }
        offset += line.len();
    }
    // A new app's schema.sql, before it has tables: only comments.
    let only_comments = schema
        .lines()
        .all(|line| line.trim().is_empty() || line.trim_start().starts_with("--"));
    if starts.is_empty() && only_comments {
        return Ok(Vec::new());
    }
    if starts.is_empty() {
        return Err(DbError::new(
            "P0405",
            "this schema has no versions: give the schema.sql that `punk check --schema` makes",
        ));
    }
    let mut out = Vec::with_capacity(starts.len());
    for (i, &(version, start)) in starts.iter().enumerate() {
        let end = starts.get(i + 1).map_or(schema.len(), |&(_, s)| s);
        // Without the blank lines between versions, which are no part of either.
        out.push((version, schema[start..end].trim_end()));
    }
    Ok(out)
}

/// `name` as an SQL identifier, in double quotes.
fn quote_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

/// What the pool reaches: the TCP port (and resolver when a host is a name) or explicit Unix
/// socket path for each host in the connection string.
#[cfg(not(target_os = "hermit"))]
impl Grants for Postgres {
    fn grants(&self) -> Vec<Grant> {
        let ports = self.pool.config.get_ports();
        let mut grants = Vec::new();
        for (i, host) in self.pool.config.get_hosts().iter().enumerate() {
            let port = ports.get(i).or(ports.first()).copied().unwrap_or(5432);
            match host {
                Host::Tcp(name) => {
                    grants.push(Grant::Connect(port));
                    if name.parse::<std::net::IpAddr>().is_err()
                        && !grants.contains(&Grant::Resolve)
                    {
                        grants.push(Grant::Resolve);
                    }
                }
                Host::Unix(dir) => {
                    let socket = dir.join(format!(".s.PGSQL.{port}"));
                    let grant = Grant::UnixSocket(socket);
                    if !grants.contains(&grant) {
                        grants.push(grant);
                    }
                }
            }
        }
        grants
    }
}

/// Whether a statement changes the session, and the word that does: `SET` (also `SET ROLE`),
/// `RESET`, `DISCARD`, `DO`, `CALL` or `EXECUTE` at the start, a call of `set_config` anywhere,
/// or `UESCAPE` anywhere (it could spell `set_config` in a way this scan doesn't decode). The
/// policies read who the user is from punk's settings, which `Db.runAs!` sets for one
/// transaction; a setting made for the session would outlive the request on a connection of the
/// pool. punk rejects such SQL when it compiles (P303); this also covers SQL that didn't go
/// through that check. A prepared statement is one statement, so only its first SQL word can
/// start one (after skipping whitespace and `--` / nested `/* ... */` comments). Strings
/// (`'...'`, `E'...'`, `$tag$...$tag$`) and comments are skipped, so words in them don't count.
fn changes_session(sql: &str) -> Option<&'static str> {
    let bytes = sql.as_bytes();
    let mut i = 0;
    let mut first_word = true;

    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        // Line comment: `-- ...`, which Postgres ends at `\n` or at `\r`.
        if b == b'-' && bytes.get(i + 1) == Some(&b'-') {
            i += 2;
            while i < bytes.len() && bytes[i] != b'\n' && bytes[i] != b'\r' {
                i += 1;
            }
            continue;
        }
        // Nested block comment: `/* ... */`
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            let mut depth = 1usize;
            i += 2;
            while i < bytes.len() && depth > 0 {
                if bytes[i] == b'/' && bytes.get(i + 1) == Some(&b'*') {
                    depth += 1;
                    i += 2;
                } else if bytes[i] == b'*' && bytes.get(i + 1) == Some(&b'/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        // Single-quoted string literal: `'...'` with `''` escapes.
        if b == b'\'' {
            i = skip_string(bytes, i, false);
            first_word = false;
            continue;
        }
        // Dollar-quoted string literal: `$$...$$` or `$tag$...$tag$`.
        if b == b'$' {
            if let Some(tag_end) = dollar_quote_end(bytes, i) {
                let tag = &bytes[i..tag_end];
                i = tag_end;
                while i + tag.len() <= bytes.len() {
                    if &bytes[i..i + tag.len()] == tag {
                        i += tag.len();
                        break;
                    }
                    i += 1;
                }
                first_word = false;
                continue;
            }
            i += 1;
            continue;
        }
        // Unicode-escaped quoted identifier: `U&"..."`
        if (b == b'U' || b == b'u')
            && bytes.get(i + 1) == Some(&b'&')
            && bytes.get(i + 2) == Some(&b'"')
        {
            let (ident, next) = read_unicode_ident(bytes, i + 3);
            i = next;
            if ident.eq_ignore_ascii_case("set_config") {
                return Some("set_config");
            }
            first_word = false;
            continue;
        }
        // Double-quoted identifier: `"..."` with `""` escapes.
        if b == b'"' {
            let (ident, next) = read_quoted_ident(bytes, i + 1);
            i = next;
            if ident.eq_ignore_ascii_case("set_config") {
                return Some("set_config");
            }
            first_word = false;
            continue;
        }
        // Bare identifier or keyword.
        if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            i += 1;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' || bytes[i] == b'$')
            {
                i += 1;
            }
            let word = &sql[start..i];
            // Escape string literal: `E'...'`, where a backslash escapes the next character
            // (`E'it\'s'`), so `\'` does not end it.
            if word.eq_ignore_ascii_case("E") && bytes.get(i) == Some(&b'\'') {
                i = skip_string(bytes, i, true);
                first_word = false;
                continue;
            }
            // `UESCAPE` picks another escape character for a `U&` identifier or string, which
            // could spell `set_config` in a way this scan doesn't decode; refuse it outright.
            if word.eq_ignore_ascii_case("UESCAPE") {
                return Some("UESCAPE");
            }
            if first_word {
                first_word = false;
                if let Some(hit) = ["SET", "RESET", "DISCARD", "DO", "CALL", "EXECUTE"]
                    .into_iter()
                    .find(|s| word.eq_ignore_ascii_case(s))
                {
                    return Some(hit);
                }
            }
            if word.eq_ignore_ascii_case("set_config") {
                return Some("set_config");
            }
            continue;
        }
        // Any other non-whitespace token (punctuation, operator, number).
        first_word = false;
        i += 1;
    }
    None
}

/// End offset (exclusive) of the single-quoted string literal whose opening `'` is at `start`.
/// `''` is a quote inside it; with `backslash` (an `E'...'` string) a backslash also escapes the
/// next character.
fn skip_string(bytes: &[u8], start: usize, backslash: bool) -> usize {
    let mut i = start + 1;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if backslash => i += 2,
            b'\'' if bytes.get(i + 1) == Some(&b'\'') => i += 2,
            b'\'' => return i + 1,
            _ => i += 1,
        }
    }
    bytes.len()
}

/// End offset (exclusive) of a dollar-quote opener (`$$` or `$tag$`) starting at `start`, if any.
fn dollar_quote_end(bytes: &[u8], start: usize) -> Option<usize> {
    let mut j = start + 1;
    if bytes.get(j) == Some(&b'$') {
        return Some(j + 1);
    }
    let first = *bytes.get(j)?;
    if !(first.is_ascii_alphabetic() || first == b'_') {
        return None;
    }
    j += 1;
    while j < bytes.len() && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_') {
        j += 1;
    }
    (bytes.get(j) == Some(&b'$')).then_some(j + 1)
}

/// Reads a double-quoted SQL identifier starting just after the opening `"`.
fn read_quoted_ident(bytes: &[u8], mut i: usize) -> (String, usize) {
    let mut out = String::new();
    while i < bytes.len() {
        if bytes[i] == b'"' {
            if bytes.get(i + 1) == Some(&b'"') {
                out.push('"');
                i += 2;
                continue;
            }
            i += 1;
            break;
        }
        out.push(bytes[i] as char);
        i += 1;
    }
    (out, i)
}

/// Reads a `U&"..."` Unicode-escaped SQL identifier starting just after `U&"`, decoding
/// `\XXXX` and `\+XXXXXX` escapes (with default `\` escape character).
fn read_unicode_ident(bytes: &[u8], mut i: usize) -> (String, usize) {
    let mut out = String::new();
    while i < bytes.len() {
        if bytes[i] == b'"' {
            if bytes.get(i + 1) == Some(&b'"') {
                out.push('"');
                i += 2;
                continue;
            }
            i += 1;
            break;
        }
        if bytes[i] == b'\\' {
            if bytes.get(i + 1) == Some(&b'\\') {
                out.push('\\');
                i += 2;
                continue;
            }
            if bytes.get(i + 1) == Some(&b'+')
                && i + 8 <= bytes.len()
                && let Ok(hex) = std::str::from_utf8(&bytes[i + 2..i + 8])
                && let Ok(code) = u32::from_str_radix(hex, 16)
                && let Some(ch) = char::from_u32(code)
            {
                out.push(ch);
                i += 8;
                continue;
            }
            if i + 5 <= bytes.len()
                && let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 5])
                && let Ok(code) = u32::from_str_radix(hex, 16)
                && let Some(ch) = char::from_u32(code)
            {
                out.push(ch);
                i += 5;
                continue;
            }
        }
        out.push(bytes[i] as char);
        i += 1;
    }
    (out, i)
}

fn run(conn: &mut Connection, sql: &str, params: &[Value]) -> Result<Rows, DbError> {
    let statement = match conn.statements.get(sql) {
        Some(statement) => statement.clone(),
        None => {
            if let Some(word) = changes_session(sql) {
                return Err(DbError::new(
                    "42501",
                    format!(
                        "the app's SQL may not change settings or the role ({word}): the policies read who the user is from punk's settings, and only `Db.runAs!` sets them, for one transaction"
                    ),
                ));
            }
            let statement = conn.client.prepare(sql).map_err(db_error)?;
            if conn.statements.len() >= STATEMENTS {
                conn.statements.clear();
            }
            conn.statements.insert(sql.to_owned(), statement.clone());
            statement
        }
    };
    check_params(&statement, params)?;
    let mut readers = Vec::with_capacity(statement.columns().len());
    for column in statement.columns() {
        readers.push(reader(column.name(), column.type_())?);
    }
    let args: Vec<Arg<'_>> = params.iter().map(Arg).collect();
    let mut iter = conn.client.query_raw(&statement, args).map_err(db_error)?;
    let mut rows = Vec::new();
    while let Some(row) = iter.next().map_err(db_error)? {
        let mut cells = Vec::with_capacity(readers.len());
        for (i, read) in readers.iter().enumerate() {
            cells.push(read(&row, i).map_err(db_error)?);
        }
        rows.push(cells);
    }
    Ok(Rows {
        columns: statement
            .columns()
            .iter()
            .map(|c| c.name().to_owned())
            .collect(),
        rows,
        affected: iter.rows_affected().unwrap_or(0),
    })
}

fn is_text(ty: &Type) -> bool {
    matches!(
        *ty,
        Type::TEXT | Type::VARCHAR | Type::BPCHAR | Type::NAME | Type::UNKNOWN
    )
}

/// Each parameter fits the type the statement wants for it, or the error says what to do.
fn check_params(statement: &Statement, params: &[Value]) -> Result<(), DbError> {
    let types = statement.params();
    if types.len() != params.len() {
        return Err(DbError::new(
            "08P01",
            format!(
                "the query has {} parameter(s), but was given {}",
                types.len(),
                params.len()
            ),
        ));
    }
    for (i, (ty, value)) in types.iter().zip(params).enumerate() {
        let fits = match value {
            Value::Null => true,
            Value::Text(_) => is_text(ty),
            Value::Int(_) => matches!(*ty, Type::INT2 | Type::INT4 | Type::INT8),
            Value::Float(_) => matches!(*ty, Type::FLOAT4 | Type::FLOAT8),
            Value::Bool(_) => *ty == Type::BOOL,
            Value::Time(_) => matches!(*ty, Type::TIMESTAMPTZ | Type::TIMESTAMP),
            Value::Uuid(_) => *ty == Type::UUID,
            Value::Json(_) => matches!(*ty, Type::JSONB | Type::JSON),
            Value::Dec(_) => *ty == Type::NUMERIC,
        };
        if let Value::Int(n) = value {
            let fits_width = match *ty {
                Type::INT2 => i16::try_from(*n).is_ok(),
                Type::INT4 => i32::try_from(*n).is_ok(),
                _ => true,
            };
            if !fits_width {
                return Err(DbError::new(
                    "22003",
                    format!(
                        "parameter ${} is {} in this query, and {n} doesn't fit in it",
                        i + 1,
                        ty.name()
                    ),
                ));
            }
        }
        if !fits {
            let given = match value {
                Value::Null => "NULL",
                Value::Text(_) => "text (Sql.text)",
                Value::Int(_) => "an int (Sql.int)",
                Value::Float(_) => "a float (Sql.float)",
                Value::Bool(_) => "a bool (Sql.bool)",
                Value::Time(_) => "a time (Sql.posix)",
                Value::Uuid(_) => "a UUID (Sql.uuid)",
                Value::Json(_) => "JSON (Sql.json)",
                Value::Dec(_) => "a Dec (Sql.dec)",
            };
            return Err(DbError::new(
                "42804",
                format!(
                    "parameter ${} is {} in this query, but the app gives {given}; give the type the query expects, or convert in the SQL (`${}::{}`)",
                    i + 1,
                    ty.name(),
                    i + 1,
                    ty.name()
                ),
            ));
        }
    }
    Ok(())
}

type Reader = fn(&postgres::Row, usize) -> Result<Value, postgres::Error>;

/// How to read a column of this type, or why punk can't.
fn reader(name: &str, ty: &Type) -> Result<Reader, DbError> {
    fn or_null<T>(value: Option<T>, f: impl FnOnce(T) -> Value) -> Value {
        value.map(f).unwrap_or(Value::Null)
    }
    Ok(match *ty {
        Type::BOOL => |row, i| Ok(or_null(row.try_get::<_, Option<bool>>(i)?, Value::Bool)),
        Type::INT2 => |row, i| {
            Ok(or_null(row.try_get::<_, Option<i16>>(i)?, |n| {
                Value::Int(n.into())
            }))
        },
        Type::INT4 => |row, i| {
            Ok(or_null(row.try_get::<_, Option<i32>>(i)?, |n| {
                Value::Int(n.into())
            }))
        },
        Type::INT8 => |row, i| Ok(or_null(row.try_get::<_, Option<i64>>(i)?, Value::Int)),
        Type::FLOAT4 => |row, i| {
            Ok(or_null(row.try_get::<_, Option<f32>>(i)?, |x| {
                Value::Float(x.into())
            }))
        },
        Type::FLOAT8 => |row, i| Ok(or_null(row.try_get::<_, Option<f64>>(i)?, Value::Float)),
        Type::TIMESTAMPTZ | Type::TIMESTAMP => |row, i| {
            Ok(or_null(row.try_get::<_, Option<Micros>>(i)?, |m| {
                m.to_value()
            }))
        },
        Type::UUID => |row, i| {
            Ok(or_null(row.try_get::<_, Option<RawUuid>>(i)?, |u| {
                Value::Uuid(u.0)
            }))
        },
        Type::JSONB | Type::JSON => |row, i| {
            Ok(or_null(row.try_get::<_, Option<RawJson>>(i)?, |j| {
                Value::Json(j.0)
            }))
        },
        Type::NUMERIC => |row, i| {
            Ok(or_null(row.try_get::<_, Option<Numeric>>(i)?, |n| {
                Value::Dec(n.0)
            }))
        },
        ref t if is_text(t) => {
            |row, i| Ok(or_null(row.try_get::<_, Option<String>>(i)?, Value::Text))
        }
        _ => {
            return Err(DbError::new(
                "0A000",
                format!(
                    "column \"{name}\" is {}; punk reads bool, int, float, text, timestamptz, uuid, jsonb and numeric columns, so convert it in the SQL (`{name}::text`)",
                    ty.name()
                ),
            ));
        }
    })
}

/// A parameter, sent as the type the statement wants. `check_params` made sure it fits.
#[derive(Debug)]
struct Arg<'a>(&'a Value);

impl ToSql for Arg<'_> {
    fn to_sql(
        &self,
        ty: &Type,
        out: &mut BytesMut,
    ) -> Result<IsNull, Box<dyn Error + Sync + Send>> {
        match self.0 {
            Value::Null => Ok(IsNull::Yes),
            Value::Text(s) => s.as_str().to_sql(ty, out),
            Value::Int(n) => match *ty {
                Type::INT2 => i16::try_from(*n)?.to_sql(ty, out),
                Type::INT4 => i32::try_from(*n)?.to_sql(ty, out),
                _ => n.to_sql(ty, out),
            },
            Value::Float(x) => match *ty {
                Type::FLOAT4 => (*x as f32).to_sql(ty, out),
                _ => x.to_sql(ty, out),
            },
            Value::Bool(b) => b.to_sql(ty, out),
            Value::Time(ms) => {
                // Postgres counts microseconds since 2000-01-01 UTC.
                let micros = ms
                    .checked_sub(PG_EPOCH_MILLIS)
                    .and_then(|m| m.checked_mul(1000))
                    .ok_or("the time is too far from 2000 for Postgres")?;
                out.extend_from_slice(&micros.to_be_bytes());
                Ok(IsNull::No)
            }
            Value::Uuid(bytes) => {
                out.extend_from_slice(bytes);
                Ok(IsNull::No)
            }
            Value::Json(text) => {
                // jsonb is a version byte, then the text; json is the text.
                if *ty == Type::JSONB {
                    out.extend_from_slice(&[1]);
                }
                out.extend_from_slice(text.as_bytes());
                Ok(IsNull::No)
            }
            Value::Dec(text) => {
                write_numeric(text, out)?;
                Ok(IsNull::No)
            }
        }
    }

    fn accepts(_: &Type) -> bool {
        true
    }

    to_sql_checked!();
}

/// 2000-01-01 UTC, where Postgres's times count from, in milliseconds since 1970.
const PG_EPOCH_MILLIS: i64 = 946_684_800_000;

/// A `timestamptz` or `timestamp` as Postgres sends it: microseconds since 2000-01-01 UTC.
struct Micros(i64);

impl Micros {
    /// As punk's `Posix`: milliseconds since 1970, rounded down. Postgres's `infinity` and
    /// `-infinity` become the largest and smallest time there is.
    fn to_value(&self) -> Value {
        match self.0 {
            i64::MAX | i64::MIN => Value::Time(self.0),
            m => Value::Time(m.div_euclid(1000) + PG_EPOCH_MILLIS),
        }
    }
}

impl<'a> postgres::types::FromSql<'a> for Micros {
    fn from_sql(_: &Type, raw: &'a [u8]) -> Result<Self, Box<dyn Error + Sync + Send>> {
        let bytes: [u8; 8] = raw.try_into().map_err(|_| "a time is 8 bytes")?;
        Ok(Micros(i64::from_be_bytes(bytes)))
    }

    fn accepts(ty: &Type) -> bool {
        matches!(*ty, Type::TIMESTAMPTZ | Type::TIMESTAMP)
    }
}

/// A `uuid` as Postgres sends it: its 16 bytes.
struct RawUuid([u8; 16]);

impl<'a> postgres::types::FromSql<'a> for RawUuid {
    fn from_sql(_: &Type, raw: &'a [u8]) -> Result<Self, Box<dyn Error + Sync + Send>> {
        Ok(RawUuid(raw.try_into().map_err(|_| "a uuid is 16 bytes")?))
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::UUID
    }
}

/// A `jsonb` or `json` as text.
struct RawJson(String);

impl<'a> postgres::types::FromSql<'a> for RawJson {
    fn from_sql(ty: &Type, raw: &'a [u8]) -> Result<Self, Box<dyn Error + Sync + Send>> {
        let text = if *ty == Type::JSONB {
            match raw.split_first() {
                Some((1, rest)) => rest,
                _ => return Err("jsonb of an unknown version".into()),
            }
        } else {
            raw
        };
        Ok(RawJson(std::str::from_utf8(text)?.to_owned()))
    }

    fn accepts(ty: &Type) -> bool {
        matches!(*ty, Type::JSONB | Type::JSON)
    }
}

/// A `numeric` as decimal text: `-12.50`, with as many digits after the point as its scale.
struct Numeric(String);

impl<'a> postgres::types::FromSql<'a> for Numeric {
    fn from_sql(_: &Type, raw: &'a [u8]) -> Result<Self, Box<dyn Error + Sync + Send>> {
        read_numeric(raw).map(Numeric)
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::NUMERIC
    }
}

/// Postgres's binary `numeric`: the number of digits, the weight of the first, the sign, the
/// scale, then the digits, each 0..9999 (base 10000).
fn read_numeric(raw: &[u8]) -> Result<String, Box<dyn Error + Sync + Send>> {
    let word = |i: usize| -> Result<u16, Box<dyn Error + Sync + Send>> {
        let b = raw.get(i..i + 2).ok_or("a numeric is cut short")?;
        Ok(u16::from_be_bytes([b[0], b[1]]))
    };
    let ndigits = word(0)? as usize;
    let weight = word(2)? as i16 as i64;
    let sign = word(4)?;
    let scale = word(6)? as usize;
    match sign {
        0x0000 | 0x4000 => {}
        0xC000 => return Err("the numeric is NaN, which a Dec can't be".into()),
        _ => return Err("the numeric is infinite, which a Dec can't be".into()),
    }
    let mut digits = Vec::with_capacity(ndigits);
    for i in 0..ndigits {
        digits.push(word(8 + 2 * i)?);
    }
    let digit = |index: i64| -> u16 {
        if index < 0 {
            0
        } else {
            digits.get(index as usize).copied().unwrap_or(0)
        }
    };
    let mut out = String::new();
    if sign == 0x4000 {
        out.push('-');
    }
    if weight < 0 {
        out.push('0');
    } else {
        for i in 0..=weight {
            if i == 0 {
                out.push_str(&digit(i).to_string());
            } else {
                out.push_str(&format!("{:04}", digit(i)));
            }
        }
    }
    if scale > 0 {
        let mut fraction = String::new();
        let mut index = weight + 1;
        while fraction.len() < scale {
            fraction.push_str(&format!("{:04}", digit(index)));
            index += 1;
        }
        fraction.truncate(scale);
        out.push('.');
        out.push_str(&fraction);
    }
    Ok(out)
}

/// Decimal text (`punk_server::is_decimal`) as Postgres's binary `numeric`.
fn write_numeric(text: &str, out: &mut BytesMut) -> Result<(), Box<dyn Error + Sync + Send>> {
    if !punk_server::is_decimal(text) {
        return Err(format!("\"{text}\" is not a decimal number").into());
    }
    let (negative, digits) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text),
    };
    let (whole, fraction) = digits.split_once('.').unwrap_or((digits, ""));
    let scale = u16::try_from(fraction.len()).map_err(|_| "too many digits after the point")?;
    // Groups of four digits, from the point outwards.
    let whole_padded = format!("{}{whole}", "0".repeat((4 - whole.len() % 4) % 4));
    let fraction_padded = format!("{fraction}{}", "0".repeat((4 - fraction.len() % 4) % 4));
    let mut groups: Vec<u16> = whole_padded
        .as_bytes()
        .chunks(4)
        .chain(fraction_padded.as_bytes().chunks(4))
        .map(|c| std::str::from_utf8(c).unwrap().parse().unwrap())
        .collect();
    let mut weight =
        i16::try_from(whole_padded.len() / 4).map_err(|_| "the number is too large")? - 1;
    while groups.first() == Some(&0) {
        groups.remove(0);
        weight -= 1;
    }
    while groups.last() == Some(&0) {
        groups.pop();
    }
    if groups.is_empty() {
        weight = 0;
    }
    let ndigits = u16::try_from(groups.len()).map_err(|_| "the number is too large")?;
    let sign: u16 = if negative && !groups.is_empty() {
        0x4000
    } else {
        0
    };
    out.extend_from_slice(&ndigits.to_be_bytes());
    out.extend_from_slice(&weight.to_be_bytes());
    out.extend_from_slice(&sign.to_be_bytes());
    out.extend_from_slice(&scale.to_be_bytes());
    for g in groups {
        out.extend_from_slice(&g.to_be_bytes());
    }
    Ok(())
}

fn db_error(e: postgres::Error) -> DbError {
    match e.as_db_error() {
        Some(db) => DbError::new(db.code().code(), db.message()),
        None => {
            // With its causes: "error performing TLS handshake: invalid peer certificate: ..."
            let mut message = e.to_string();
            let mut source = e.source();
            while let Some(cause) = source {
                let cause_text = cause.to_string();
                if !message.contains(&cause_text) {
                    message.push_str(": ");
                    message.push_str(&cause_text);
                }
                source = cause.source();
            }
            if message.contains("server does not support TLS") {
                message.push_str(
                    " (a database that isn't on this machine needs TLS; for one on a private network, add sslmode=disable to the connection string)",
                );
            } else if message.contains("UnknownIssuer") {
                message.push_str(
                    " (punk checks the server's certificate: give the authority that signed it with sslrootcert=<file.pem> or DATABASE_CA)",
                );
            }
            DbError::new(e.code().map(|c| c.code()).unwrap_or("08000"), message)
        }
    }
}

#[cfg(test)]
mod tests;
