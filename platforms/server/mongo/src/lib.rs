//! A Mongo database for punk's server platform: the official Mongo driver as a
//! [`punk_server::Documents`]. The wiring of an app makes one, says which collections the app
//! may read and which it may change, and hands it to the app with
//! [`punk_server::App::with_documents`]; the app never sees the connection string.
//!
//! - The app's operations come as a [`Filter`], [`Change`]s and plain values, and this crate
//!   writes Mongo's operators for them (`$eq`, `$in`, `$set`, `$inc`, ...). A value is always
//!   data: punk-server refuses a key that starts with `$` anywhere in a value, so a value from a
//!   request can't become an operator, and no operation runs JavaScript (`$where`).
//! - Only the collections the wiring allows ([`Mongo::allow`]): any other is error "13"
//!   (Unauthorized), also when the database user could use it.
//! - The driver keeps a pool of connections and reconnects by itself; an operation that finds
//!   no server within 5 seconds (unless the connection string says otherwise) is error "6"
//!   (HostUnreachable).
//! - Errors carry Mongo's error code as text: "11000" for a duplicate key.
//! - TLS as the connection string says (`tls=true`, `tlsCAFile=<file.pem>`; `mongodb+srv://`
//!   has it by itself), and without `tls` for every server that isn't on this machine: a
//!   connection over a network is not quietly without TLS (`tls=false` says it may be, for a
//!   private network). The server's certificate is checked against Mozilla's list (built in),
//!   or only the authorities in `tlsCAFile`.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use ambit_lockdown::{Grant, Grants};
pub use mongodb::bson;
use mongodb::bson::{Bson, Document, doc};
use mongodb::error::{ErrorKind, WriteFailure};
use mongodb::event::{EventHandler, cmap::CmapEvent};
use mongodb::options::{ClientOptions, ServerAddress, Tls, TlsOptions, TransactionOptions};
use mongodb::{Client, ClientSession, Collection, Database};
use punk_server::{
    Accumulator, Change, Comparison, DbError, Doc, Documents, DocumentsTransaction, Filter, Order,
    Search, Stage,
};

/// Shared Tokio runtime backing async MongoDB operations and client-side request deadlines.
static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime for punk-server-mongo")
});

/// Short bounded timeout for aborting an open Mongo transaction on rollback/drop so rollbacks
/// still complete after a request hits its deadline (ADR 0010).
const ROLLBACK_TIMEOUT: Duration = Duration::from_secs(2);

/// CMAP supplies completed checkout durations, including failures. Discard
/// addresses, connection IDs and reasons; unrelated events are not samples.
fn checkout_duration(event: CmapEvent) -> Option<Duration> {
    match event {
        CmapEvent::ConnectionCheckedOut(event) => Some(event.duration),
        CmapEvent::ConnectionCheckoutFailed(event) => Some(event.duration),
        _ => None,
    }
}

/// Converts a remaining request duration into a server-side `maxTimeMS` duration, rounding
/// non-zero durations up to the next millisecond so sub-millisecond remainders do not truncate
/// to zero.
fn max_time_duration(remaining: Duration) -> Duration {
    let ms = remaining
        .as_nanos()
        .div_ceil(1_000_000)
        .max(1)
        .min(i32::MAX as u128) as u64;
    Duration::from_millis(ms)
}

/// Runs an async Mongo operation under the active incoming request deadline (ADR 0010).
///
/// Passes the remaining budget to `build` so operations that support server-side `maxTimeMS` can
/// set it, and wraps the future in `tokio::time::timeout` so network stalls, server selection,
/// writes, and commits are bounded on the client side as well.
fn run_with_deadline<T, F>(build: impl FnOnce(Option<Duration>) -> F) -> Result<T, DbError>
where
    F: Future<Output = Result<T, mongodb::error::Error>>,
{
    let remaining = punk_server::remaining_timeout();
    if remaining == Some(Duration::ZERO) {
        punk_server::mark_request_timeout();
        return Err(DbError::new("50", "request timed out"));
    }
    let max_time = remaining.map(max_time_duration);
    let fut = build(max_time);
    let outcome = RUNTIME.block_on(async move {
        match remaining {
            Some(limit) => match tokio::time::timeout(limit, fut).await {
                Ok(res) => Ok(res.map_err(mongo_error)),
                Err(_) => Err(()),
            },
            None => Ok(fut.await.map_err(mongo_error)),
        }
    });
    match outcome {
        Err(()) => {
            punk_server::mark_request_timeout();
            Err(DbError::new("50", "request timed out"))
        }
        Ok(Err(err)) => {
            if remaining.is_some()
                && (err.code == "50" || punk_server::remaining_timeout() == Some(Duration::ZERO))
            {
                punk_server::mark_request_timeout();
            }
            Err(err)
        }
        Ok(Ok(value)) => Ok(value),
    }
}

/// Aborts a Mongo session's transaction under a short bounded timeout independent of the
/// request's (possibly expired) deadline.
fn abort_bounded(mut session: ClientSession) -> Result<(), DbError> {
    RUNTIME.block_on(async move {
        match tokio::time::timeout(ROLLBACK_TIMEOUT, session.abort_transaction()).await {
            Ok(res) => res.map_err(mongo_error),
            Err(_) => Err(DbError::new("50", "transaction rollback timed out")),
        }
    })
}

/// What the app may do with a collection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    /// `Mongo.all!`, `Mongo.first!` and `Mongo.count!`.
    Read,
    /// Those, and `Mongo.insert!`, `Mongo.insertIfNew!`, `Mongo.update!` and `Mongo.delete!`.
    ReadWrite,
}

/// One Mongo database, and the collections of it the app may use.
#[derive(Clone)]
pub struct Mongo {
    client: Client,
    database: Database,
    allowed: HashMap<String, Access>,
    hosts: Vec<ServerAddress>,
    srv: bool,
    tls: bool,
}

impl Mongo {
    /// Connects to the database `database` of the server(s) in `uri`
    /// (`mongodb://app:password@localhost:27017`). The app may use no collection until
    /// [`Mongo::allow`] says so. Connecting doesn't wait for the server: an operation does.
    pub fn connect(uri: &str, database: &str) -> Result<Self, DbError> {
        #[cfg(target_os = "hermit")]
        if uri.starts_with("mongodb+srv://") {
            return Err(DbError::new(
                "2",
                "SRV isn't supported on Hermit; list the replica-set hosts",
            ));
        }
        let mut options = RUNTIME
            .block_on(async { ClientOptions::parse(uri).await })
            .map_err(|e| DbError::new("2", format!("bad connection string: {e}")))?;
        options
            .server_selection_timeout
            .get_or_insert(Duration::from_secs(5));
        options
            .connect_timeout
            .get_or_insert(Duration::from_secs(5));
        options.app_name.get_or_insert_with(|| "punk".to_owned());
        let metrics = punk_server::pool_metrics::PoolMetrics::capture();
        if metrics.is_enabled() {
            options.cmap_event_handler = Some(EventHandler::callback(move |event| {
                if let Some(duration) = checkout_duration(event) {
                    metrics.mongo_wait(duration);
                }
            }));
        }
        if options.tls.is_none() && !options.hosts.iter().all(is_local) {
            options.tls = Some(Tls::Enabled(TlsOptions::default()));
        }
        let srv = uri.starts_with("mongodb+srv://");
        let tls = srv || matches!(options.tls, Some(Tls::Enabled(_)));
        let hosts = options.hosts.clone();
        let client = {
            let _guard = RUNTIME.enter();
            Client::with_options(options).map_err(mongo_error)?
        };
        Ok(Self {
            database: client.database(database),
            client,
            allowed: HashMap::new(),
            hosts,
            srv,
            tls,
        })
    }

    /// Runs an async Mongo driver action or future on the crate's internal Tokio runtime, for
    /// wiring and tests that call [`Mongo::collection`] or [`Mongo::database`] directly.
    pub fn block_on<F: std::future::IntoFuture>(&self, future: F) -> F::Output {
        RUNTIME.block_on(future.into_future())
    }

    /// Whether the connection has TLS (the wiring logs it).
    pub fn tls(&self) -> bool {
        self.tls
    }

    /// Lets the app use the collection, to read or also to change.
    pub fn allow(mut self, collection: &str, access: Access) -> Self {
        self.allowed.insert(collection.to_owned(), access);
        self
    }

    /// Lets the app read and write the collections declared in `capabilities.json`
    /// (`"capabilities"."mongo"."collections"`).
    pub fn allow_from_capabilities(mut self, capabilities_json: &str) -> Result<Self, DbError> {
        let collections = punk_server::capabilities::mongo_collections(capabilities_json)
            .map_err(|e| DbError::new("2", e))?;
        for collection in collections {
            punk_server::documents::check_collection(&collection)?;
            self = self.allow(&collection, Access::ReadWrite);
        }
        Ok(self)
    }

    /// The collection as the driver gives it, for the wiring and for tests (indexes, setup,
    /// checks): not limited to what the app may do.
    pub fn collection(&self, name: &str) -> Collection<Document> {
        self.database.collection(name)
    }

    /// The driver's database, for the wiring and for tests.
    pub fn database(&self) -> &Database {
        &self.database
    }

    /// Makes sure the collection has a unique index on the field, for the wiring.
    pub fn unique_index(&self, collection: &str, field: &str) -> Result<(), DbError> {
        let index = mongodb::IndexModel::builder()
            .keys(doc! { field: 1 })
            .options(
                mongodb::options::IndexOptions::builder()
                    .unique(true)
                    .build(),
            )
            .build();
        let coll = self.collection(collection);
        self.block_on(coll.create_index(index))
            .map(|_| ())
            .map_err(mongo_error)
    }

    /// Applies the app's `mongo.json` (what `punk check --schema` writes next to it): makes the
    /// collections it names, the indexes it declares and the validators it gives (the JSON
    /// schema of a collection's decoder: another document is error "121"), and drops the
    /// indexes and validators punk made that it no longer declares, in any collection. Indexes punk makes are named `punk_...`; others
    /// (`_id`, the wiring's [`Mongo::unique_index`]) stay, and one with the same fields and
    /// uniqueness counts as there already. For the wiring, when the server starts: not limited
    /// to the collections the app may use.
    pub fn apply(&self, mongo_json: &str) -> Result<(), DbError> {
        let schema = schema::parse(mongo_json)?;
        self.block_on(async {
            let existing = self
                .database
                .list_collection_names()
                .await
                .map_err(mongo_error)?;
            for collection in &schema {
                if !existing.contains(&collection.name) {
                    match self.database.create_collection(&collection.name).await {
                        Ok(()) => tracing::info!(collection = collection.name, "collection made"),
                        // Made by another server at the same moment.
                        Err(e) if mongo_error(e.clone()).code == "48" => {}
                        Err(e) => return Err(mongo_error(e)),
                    }
                }
            }
            let mut names = existing;
            for collection in &schema {
                if !names.contains(&collection.name) {
                    names.push(collection.name.clone());
                }
            }
            let mut validators: HashMap<String, Option<Document>> = HashMap::new();
            let mut specs = self
                .database
                .list_collections()
                .await
                .map_err(mongo_error)?;
            while specs.advance().await.map_err(mongo_error)? {
                let spec = specs.deserialize_current().map_err(mongo_error)?;
                validators.insert(spec.name, spec.options.validator);
            }
            for name in &names {
                let declared = schema.iter().find(|c| &c.name == name);
                // The validator: the one declared, or none when punk's is no longer declared.
                let have = validators.get(name).cloned().flatten();
                let punks = have
                    .as_ref()
                    .and_then(|v| v.get_document("$jsonSchema").ok())
                    .and_then(|s| s.get_str("title").ok())
                    == Some("punk");
                let want = declared.and_then(|c| c.validator.clone());
                let set = match &want {
                    Some(want) => {
                        have.as_ref()
                            .and_then(|v| v.get_document("$jsonSchema").ok())
                            != Some(want)
                    }
                    None => punks,
                };
                if set {
                    let validator = match want {
                        Some(want) => doc! { "$jsonSchema": want },
                        None => Document::new(),
                    };
                    self.database
                        .run_command(doc! {
                            "collMod": name,
                            "validator": validator,
                            "validationLevel": "strict",
                            "validationAction": "error",
                        })
                        .await
                        .map_err(mongo_error)?;
                    tracing::info!(collection = name, "validator set");
                }
                let coll = self.collection(name);
                let declared: &[schema::Index] =
                    declared.map(|c| c.indexes.as_slice()).unwrap_or(&[]);
                let mut indexes: Vec<mongodb::IndexModel> = Vec::new();
                let mut index_cursor = coll.list_indexes().await.map_err(mongo_error)?;
                while index_cursor.advance().await.map_err(mongo_error)? {
                    indexes.push(index_cursor.deserialize_current().map_err(mongo_error)?);
                }
                for index in &indexes {
                    let Some(have) = index.options.as_ref().and_then(|o| o.name.clone()) else {
                        continue;
                    };
                    if have.starts_with("punk_") && !declared.iter().any(|d| d.name() == have) {
                        coll.drop_index(&have).await.map_err(mongo_error)?;
                        tracing::info!(collection = name, index = have, "index dropped");
                    }
                }
                for want in declared {
                    let keys = want.keys();
                    let there = indexes.iter().any(|index| {
                        let unique = index
                            .options
                            .as_ref()
                            .and_then(|o| o.unique)
                            .unwrap_or(false);
                        index.keys == keys && unique == want.unique
                    });
                    if there {
                        continue;
                    }
                    let model = mongodb::IndexModel::builder()
                        .keys(keys)
                        .options(
                            mongodb::options::IndexOptions::builder()
                                .name(want.name())
                                .unique(want.unique)
                                .build(),
                        )
                        .build();
                    coll.create_index(model).await.map_err(mongo_error)?;
                    tracing::info!(collection = name, index = want.name(), "index made");
                }
            }
            Ok(())
        })
    }

    fn may(&self, collection: &str, write: bool) -> Result<Collection<Document>, DbError> {
        match self.allowed.get(collection) {
            Some(Access::ReadWrite) => {}
            Some(Access::Read) if !write => {}
            Some(Access::Read) => {
                return Err(DbError::new(
                    "13",
                    format!("the app may read the collection {collection:?}, not change it"),
                ));
            }
            None => {
                return Err(DbError::new(
                    "13",
                    format!("the app may not use the collection {collection:?}"),
                ));
            }
        }
        Ok(self.collection(collection))
    }
}

impl Mongo {
    fn find_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        search: &Search,
    ) -> Result<Vec<Doc>, DbError> {
        let coll = self.may(collection, false)?;
        let filter = filter_doc(&search.filter)?;
        let sort = (!search.sort.is_empty()).then(|| sort_doc(&search.sort));
        let skip = search.skip;
        let limit = search.limit.map(|l| i64::try_from(l).unwrap_or(i64::MAX));
        run_with_deadline(|max_time| async move {
            let mut find = coll.find(filter).skip(skip);
            if let Some(sort) = sort {
                find = find.sort(sort);
            }
            if let Some(limit) = limit {
                find = find.limit(limit);
            }
            if let Some(max_time) = max_time {
                find = find.max_time(max_time);
            }
            let mut found = Vec::new();
            match session {
                None => {
                    let mut cursor = find.await?;
                    while cursor.advance().await? {
                        found.push(from_document(cursor.deserialize_current()?));
                    }
                }
                Some(session) => {
                    let mut cursor = find.session(&mut *session).await?;
                    while cursor.advance(&mut *session).await? {
                        found.push(from_document(cursor.deserialize_current()?));
                    }
                }
            }
            Ok(found)
        })
    }

    /// The pipeline of an aggregation: `$match` (the filter), the stages, `$sort`, `$skip`,
    /// `$limit`, and `$count` for a count. Every collection a `$lookup` reads has to be one the
    /// app may read.
    fn aggregate_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        search: &Search,
        stages: &[Stage],
        count: bool,
    ) -> Result<Vec<Document>, DbError> {
        let coll = self.may(collection, false)?;
        let mut pipeline = vec![doc! { "$match": filter_doc(&search.filter)? }];
        for stage in stages {
            pipeline.push(match stage {
                Stage::Lookup {
                    from,
                    local_field,
                    foreign_field,
                    as_field,
                } => {
                    self.may(from, false)?;
                    doc! { "$lookup": {
                        "from": from,
                        "localField": local_field,
                        "foreignField": foreign_field,
                        "as": as_field,
                    } }
                }
                Stage::Group { key, fields } => {
                    let mut group = doc! { "_id": format!("${key}") };
                    for (name, accumulator) in fields {
                        let value = match accumulator {
                            Accumulator::Count => doc! { "$sum": 1 },
                            Accumulator::Sum(field) => doc! { "$sum": format!("${field}") },
                            Accumulator::Min(field) => doc! { "$min": format!("${field}") },
                            Accumulator::Max(field) => doc! { "$max": format!("${field}") },
                            Accumulator::Avg(field) => doc! { "$avg": format!("${field}") },
                        };
                        group.insert(name, value);
                    }
                    doc! { "$group": group }
                }
            });
        }
        if !search.sort.is_empty() {
            pipeline.push(doc! { "$sort": sort_doc(&search.sort) });
        }
        if search.skip > 0 {
            pipeline.push(doc! { "$skip": i64::try_from(search.skip).unwrap_or(i64::MAX) });
        }
        if let Some(limit) = search.limit {
            pipeline.push(doc! { "$limit": i64::try_from(limit).unwrap_or(i64::MAX) });
        }
        if count {
            pipeline.push(doc! { "$count": "n" });
        }
        run_with_deadline(|max_time| async move {
            let mut aggregate = coll.aggregate(pipeline);
            if let Some(max_time) = max_time {
                aggregate = aggregate.max_time(max_time);
            }
            let mut found = Vec::new();
            match session {
                None => {
                    let mut cursor = aggregate.await?;
                    while cursor.advance().await? {
                        found.push(cursor.deserialize_current()?);
                    }
                }
                Some(session) => {
                    let mut cursor = aggregate.session(&mut *session).await?;
                    while cursor.advance(&mut *session).await? {
                        found.push(cursor.deserialize_current()?);
                    }
                }
            }
            Ok(found)
        })
    }

    fn aggregate_docs(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<Vec<Doc>, DbError> {
        Ok(self
            .aggregate_in(session, collection, search, stages, false)?
            .into_iter()
            .map(from_document)
            .collect())
    }

    fn aggregate_count_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<u64, DbError> {
        let found = self.aggregate_in(session, collection, search, stages, true)?;
        // `$count` gives no document at all for none.
        Ok(match found.first().and_then(|d| d.get("n")) {
            Some(Bson::Int32(n)) => u64::try_from(*n).unwrap_or(0),
            Some(Bson::Int64(n)) => u64::try_from(*n).unwrap_or(0),
            _ => 0,
        })
    }

    fn count_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        search: &Search,
    ) -> Result<u64, DbError> {
        let coll = self.may(collection, false)?;
        let filter = filter_doc(&search.filter)?;
        let skip = search.skip;
        let limit = search.limit;
        run_with_deadline(|max_time| async move {
            let mut count = coll.count_documents(filter);
            if skip > 0 {
                count = count.skip(skip);
            }
            if let Some(limit) = limit {
                count = count.limit(limit);
            }
            if let Some(max_time) = max_time {
                count = count.max_time(max_time);
            }
            match session {
                None => count.await,
                Some(session) => count.session(session).await,
            }
        })
    }

    fn insert_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        document: &Doc,
    ) -> Result<(), DbError> {
        let coll = self.may(collection, true)?;
        let Bson::Document(document) = to_bson(document)? else {
            return Err(DbError::new("2", "a document is an object"));
        };
        run_with_deadline(|_max_time| async move {
            let insert = coll.insert_one(document);
            match session {
                None => insert.await?,
                Some(session) => insert.session(session).await?,
            };
            Ok(())
        })
    }

    fn update_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        filter: &Filter,
        changes: &[Change],
    ) -> Result<u64, DbError> {
        let coll = self.may(collection, true)?;
        let filter = filter_doc(filter)?;
        if changes.is_empty() {
            return run_with_deadline(|max_time| async move {
                let mut count = coll.count_documents(filter);
                if let Some(max_time) = max_time {
                    count = count.max_time(max_time);
                }
                match session {
                    None => count.await,
                    Some(session) => count.session(session).await,
                }
            });
        }
        let mut set = Document::new();
        let mut unset = Document::new();
        let mut inc = Document::new();
        for change in changes {
            match change {
                Change::Set(field, value) => {
                    set.insert(field, to_bson(value)?);
                }
                Change::Unset(field) => {
                    unset.insert(field, "");
                }
                Change::Increment(field, n) => {
                    inc.insert(field, *n);
                }
            }
        }
        let mut update = Document::new();
        for (op, part) in [("$set", set), ("$unset", unset), ("$inc", inc)] {
            if !part.is_empty() {
                update.insert(op, part);
            }
        }
        run_with_deadline(|_max_time| async move {
            let update = coll.update_many(filter, update);
            let result = match session {
                None => update.await?,
                Some(session) => update.session(session).await?,
            };
            Ok(result.matched_count)
        })
    }

    fn delete_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        filter: &Filter,
    ) -> Result<u64, DbError> {
        let coll = self.may(collection, true)?;
        let filter = filter_doc(filter)?;
        run_with_deadline(|_max_time| async move {
            let delete = coll.delete_many(filter);
            let result = match session {
                None => delete.await?,
                Some(session) => delete.session(session).await?,
            };
            Ok(result.deleted_count)
        })
    }
}

impl Documents for Mongo {
    fn ping(&self) -> Result<(), DbError> {
        run_with_deadline(|_| async {
            self.database
                .run_command(doc! { "ping": 1 })
                .await
                .map(|_| ())
        })
    }
    fn find(&self, collection: &str, search: &Search) -> Result<Vec<Doc>, DbError> {
        self.find_in(None, collection, search)
    }

    fn count(&self, collection: &str, search: &Search) -> Result<u64, DbError> {
        self.count_in(None, collection, search)
    }

    fn insert(&self, collection: &str, document: &Doc) -> Result<(), DbError> {
        self.insert_in(None, collection, document)
    }

    fn update(
        &self,
        collection: &str,
        filter: &Filter,
        changes: &[Change],
    ) -> Result<u64, DbError> {
        self.update_in(None, collection, filter, changes)
    }

    fn delete(&self, collection: &str, filter: &Filter) -> Result<u64, DbError> {
        self.delete_in(None, collection, filter)
    }

    fn aggregate(
        &self,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<Vec<Doc>, DbError> {
        self.aggregate_docs(None, collection, search, stages)
    }

    fn aggregate_count(
        &self,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<u64, DbError> {
        self.aggregate_count_in(None, collection, search, stages)
    }

    /// A transaction in a session of its own. Mongo has transactions on a replica set (one
    /// server of its own is enough: `--replSet`); a standalone server gives error "20".
    fn begin(&self) -> Result<Box<dyn DocumentsTransaction>, DbError> {
        let client = self.client.clone();
        let session = run_with_deadline(|max_time| async move {
            let mut session = client.start_session().await?;
            let mut tx = session.start_transaction();
            if let Some(max_time) = max_time {
                tx = tx.with_options(
                    TransactionOptions::builder()
                        .max_commit_time(max_time)
                        .build(),
                );
            }
            tx.await?;
            Ok(session)
        })?;
        Ok(Box::new(MongoTransaction {
            mongo: self.clone(),
            session: Mutex::new(Some(session)),
        }))
    }
}

/// The transaction of `Mongo.transaction!`: the operations run in its session. Dropped without a
/// commit, it aborts under a short bounded timeout.
struct MongoTransaction {
    mongo: Mongo,
    session: Mutex<Option<ClientSession>>,
}

impl MongoTransaction {
    fn with<R>(
        &self,
        f: impl FnOnce(&mut ClientSession) -> Result<R, DbError>,
    ) -> Result<R, DbError> {
        let mut guard = self
            .session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(session) = guard.as_mut() else {
            return Err(DbError::new("20", "the Mongo transaction has ended"));
        };
        f(session)
    }
}

impl Documents for MongoTransaction {
    fn find(&self, collection: &str, search: &Search) -> Result<Vec<Doc>, DbError> {
        self.with(|s| self.mongo.find_in(Some(s), collection, search))
    }

    fn count(&self, collection: &str, search: &Search) -> Result<u64, DbError> {
        self.with(|s| self.mongo.count_in(Some(s), collection, search))
    }

    fn insert(&self, collection: &str, document: &Doc) -> Result<(), DbError> {
        self.with(|s| self.mongo.insert_in(Some(s), collection, document))
    }

    fn update(
        &self,
        collection: &str,
        filter: &Filter,
        changes: &[Change],
    ) -> Result<u64, DbError> {
        self.with(|s| self.mongo.update_in(Some(s), collection, filter, changes))
    }

    fn delete(&self, collection: &str, filter: &Filter) -> Result<u64, DbError> {
        self.with(|s| self.mongo.delete_in(Some(s), collection, filter))
    }

    fn aggregate(
        &self,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<Vec<Doc>, DbError> {
        self.with(|s| {
            self.mongo
                .aggregate_docs(Some(s), collection, search, stages)
        })
    }

    fn aggregate_count(
        &self,
        collection: &str,
        search: &Search,
        stages: &[Stage],
    ) -> Result<u64, DbError> {
        self.with(|s| {
            self.mongo
                .aggregate_count_in(Some(s), collection, search, stages)
        })
    }

    fn begin(&self) -> Result<Box<dyn DocumentsTransaction>, DbError> {
        Err(DbError::new(
            "20",
            "a Mongo transaction is open already: transactions don't nest",
        ))
    }
}

impl DocumentsTransaction for MongoTransaction {
    fn commit(self: Box<Self>) -> Result<(), DbError> {
        let Some(mut session) = self
            .session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        else {
            return Err(DbError::new("20", "the Mongo transaction has ended"));
        };
        if punk_server::remaining_timeout() == Some(Duration::ZERO) {
            let _ = abort_bounded(session);
            punk_server::mark_request_timeout();
            return Err(DbError::new("50", "request timed out"));
        }
        run_with_deadline(|_max_time| async move { session.commit_transaction().await })
    }

    fn rollback(self: Box<Self>) -> Result<(), DbError> {
        let Some(session) = self
            .session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        else {
            return Ok(());
        };
        abort_bounded(session)
    }
}

impl Drop for MongoTransaction {
    fn drop(&mut self) {
        if let Some(session) = self
            .session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            let _ = abort_bounded(session);
        }
    }
}

/// What the driver reaches: the port of each server in the connection string, and the
/// resolver when one is a name. With `mongodb+srv://` the servers come from DNS, on Mongo's
/// default port.
impl Grants for Mongo {
    fn grants(&self) -> Vec<Grant> {
        let mut grants = Vec::new();
        let mut add = |grant: Grant| {
            if !grants.contains(&grant) {
                grants.push(grant);
            }
        };
        if self.srv {
            add(Grant::Resolve);
            add(Grant::Connect(27017));
        }
        for host in &self.hosts {
            if let ServerAddress::Tcp { host, port } = host {
                add(Grant::Connect(port.unwrap_or(27017)));
                if host.parse::<std::net::IpAddr>().is_err() {
                    add(Grant::Resolve);
                }
            }
        }
        grants
    }
}

// --- Filters and values as BSON -----------------------------------------------------------

/// The filter as Mongo's query document. The operators are written here, never taken from
/// the app.
pub fn filter_doc(filter: &Filter) -> Result<Document, DbError> {
    Ok(match filter {
        Filter::All(filters) if filters.is_empty() => Document::new(),
        Filter::All(filters) => doc! { "$and": filter_list(filters)? },
        // No document has an `_id` in an empty list.
        Filter::Any(filters) if filters.is_empty() => doc! { "_id": { "$in": [] } },
        Filter::Any(filters) => doc! { "$or": filter_list(filters)? },
        Filter::Compare { field, op, value } => {
            let op = match op {
                Comparison::Equals => "$eq",
                Comparison::NotEquals => "$ne",
                Comparison::LessThan => "$lt",
                Comparison::AtMost => "$lte",
                Comparison::GreaterThan => "$gt",
                Comparison::AtLeast => "$gte",
                Comparison::OneOf => "$in",
            };
            let mut compare = Document::new();
            compare.insert(op, to_bson(value)?);
            let mut out = Document::new();
            out.insert(field, compare);
            out
        }
        Filter::Exists { field, exists } => {
            let mut out = Document::new();
            out.insert(field, doc! { "$exists": *exists });
            out
        }
    })
}

fn filter_list(filters: &[Filter]) -> Result<Vec<Document>, DbError> {
    filters.iter().map(filter_doc).collect()
}

fn sort_doc(sort: &[(String, Order)]) -> Document {
    let mut out = Document::new();
    for (field, order) in sort {
        out.insert(
            field,
            match order {
                Order::Ascending => 1,
                Order::Descending => -1,
            },
        );
    }
    out
}

/// A value of the app as BSON. An int is an int64, a time a date.
pub fn to_bson(value: &Doc) -> Result<Bson, DbError> {
    Ok(match value {
        Doc::Null => Bson::Null,
        Doc::Text(s) => Bson::String(s.clone()),
        Doc::Int(n) => Bson::Int64(*n),
        Doc::Float(x) => Bson::Double(*x),
        Doc::Bool(b) => Bson::Boolean(*b),
        Doc::List(items) => Bson::Array(items.iter().map(to_bson).collect::<Result<_, _>>()?),
        Doc::Object(fields) => {
            let mut out = Document::new();
            for (key, item) in fields {
                out.insert(key, to_bson(item)?);
            }
            Bson::Document(out)
        }
        Doc::ObjectId(hex) => Bson::ObjectId(
            bson::oid::ObjectId::parse_str(hex)
                .map_err(|_| DbError::new("2", format!("{hex:?} is not an ObjectId")))?,
        ),
        Doc::Time(ms) => Bson::DateTime(bson::DateTime::from_millis(*ms)),
        Doc::Other(what) => {
            return Err(DbError::new("2", format!("can't store {what}")));
        }
    })
}

/// A document Mongo gave, as a value the app's decoders read.
pub fn from_document(document: Document) -> Doc {
    Doc::Object(
        document
            .into_iter()
            .map(|(key, value)| (key, from_bson(value)))
            .collect(),
    )
}

fn from_bson(value: Bson) -> Doc {
    match value {
        Bson::Null | Bson::Undefined => Doc::Null,
        Bson::String(s) => Doc::Text(s),
        Bson::Int32(n) => Doc::Int(n.into()),
        Bson::Int64(n) => Doc::Int(n),
        Bson::Double(x) => Doc::Float(x),
        Bson::Boolean(b) => Doc::Bool(b),
        Bson::Array(items) => Doc::List(items.into_iter().map(from_bson).collect()),
        Bson::Document(document) => from_document(document),
        Bson::ObjectId(id) => Doc::ObjectId(id.to_hex()),
        Bson::DateTime(at) => Doc::Time(at.timestamp_millis()),
        other => Doc::Other(format!("a BSON {:?}", other.element_type())),
    }
}

/// The driver's error as Mongo's error code and message.
fn mongo_error(e: mongodb::error::Error) -> DbError {
    match e.kind.as_ref() {
        ErrorKind::Command(c) => DbError::new(c.code.to_string(), c.message.clone()),
        ErrorKind::Write(WriteFailure::WriteError(w)) => {
            DbError::new(w.code.to_string(), w.message.clone())
        }
        ErrorKind::Write(WriteFailure::WriteConcernError(w)) => {
            DbError::new(w.code.to_string(), w.message.clone())
        }
        ErrorKind::ServerSelection { .. }
        | ErrorKind::Io(_)
        | ErrorKind::ConnectionPoolCleared { .. }
        | ErrorKind::DnsResolve { .. } => DbError::new("6", e.to_string()),
        ErrorKind::Authentication { .. } => DbError::new("18", e.to_string()),
        _ => DbError::new("1", e.to_string()),
    }
}

/// A Mongo database for tests: `PUNK_TEST_MONGO` (a connection string), or none.
pub mod testing {
    use super::*;

    /// A fresh, empty database `name` of the test server, where the app may use these
    /// collections. `None` when there is no test server, unless `PUNK_REQUIRE_MONGO` is set (as
    /// in CI): then it panics.
    pub fn database(name: &str, collections: &[(&str, Access)]) -> Option<Mongo> {
        let Ok(uri) = std::env::var("PUNK_TEST_MONGO") else {
            assert!(
                std::env::var_os("PUNK_REQUIRE_MONGO").is_none(),
                "PUNK_REQUIRE_MONGO is set, but PUNK_TEST_MONGO isn't"
            );
            eprintln!("no PUNK_TEST_MONGO: skipping {name}");
            return None;
        };
        let mut mongo = Mongo::connect(&uri, name).unwrap();
        mongo.block_on(mongo.database.drop()).unwrap();
        for (collection, access) in collections {
            mongo = mongo.allow(collection, *access);
        }
        Some(mongo)
    }

    /// A fresh, empty database `name` of the test server with the collections declared in
    /// `capabilities_json` allowed and `mongo_json` applied. `None` when there is no test server,
    /// unless `PUNK_REQUIRE_MONGO` is set.
    pub fn database_with_capabilities(
        name: &str,
        mongo_json: &str,
        capabilities_json: &str,
    ) -> Option<Mongo> {
        let mongo = database(name, &[])?;
        let mongo = mongo.allow_from_capabilities(capabilities_json).unwrap();
        mongo.apply(mongo_json).unwrap();
        Some(mongo)
    }
}

/// `mongo.json`: the collections of the app and their indexes, as `punk check --schema` writes
/// them. Read with a small JSON reader of its own (no JSON crate for one file).
mod schema {
    use super::*;

    pub struct Collection {
        pub name: String,
        pub indexes: Vec<Index>,
        /// The JSON schema of the documents it takes.
        pub validator: Option<Document>,
    }

    pub struct Index {
        pub fields: Vec<String>,
        pub unique: bool,
    }

    impl Index {
        /// `punk_owner_created`, `punk_url_unique`.
        pub fn name(&self) -> String {
            let mut name = format!("punk_{}", self.fields.join("_"));
            if self.unique {
                name.push_str("_unique");
            }
            name
        }

        pub fn keys(&self) -> Document {
            let mut keys = Document::new();
            for field in &self.fields {
                keys.insert(field, 1);
            }
            keys
        }
    }

    fn bad(message: impl Into<String>) -> DbError {
        DbError::new("2", format!("mongo.json: {}", message.into()))
    }

    pub fn parse(text: &str) -> Result<Vec<Collection>, DbError> {
        let mut json = Json {
            text: text.as_bytes(),
            at: 0,
        };
        let value = json.value()?;
        json.space();
        if json.at != json.text.len() {
            return Err(bad("text after the end"));
        }
        let Bson::Document(top) = value else {
            return Err(bad("not an object"));
        };
        let collections = top
            .get_array("collections")
            .map_err(|_| bad("no list \"collections\""))?;
        let mut out = Vec::new();
        for c in collections {
            let Bson::Document(c) = c else {
                return Err(bad("a collection is not an object"));
            };
            let name = c
                .get_str("name")
                .map_err(|_| bad("a collection without a name"))?;
            punk_server::documents::check_collection(name)?;
            let mut indexes = Vec::new();
            for index in c
                .get_array("indexes")
                .map_err(|_| bad(format!("{name}: no list \"indexes\"")))?
            {
                let Bson::Document(index) = index else {
                    return Err(bad(format!("{name}: an index is not an object")));
                };
                let mut fields = Vec::new();
                for key in index
                    .get_array("keys")
                    .map_err(|_| bad(format!("{name}: an index without keys")))?
                {
                    let Bson::String(field) = key else {
                        return Err(bad(format!("{name}: a key is not text")));
                    };
                    punk_server::documents::check_field(field)?;
                    fields.push(field.clone());
                }
                if fields.is_empty() {
                    return Err(bad(format!("{name}: an index without keys")));
                }
                let unique = index
                    .get_bool("unique")
                    .map_err(|_| bad(format!("{name}: an index without \"unique\"")))?;
                indexes.push(Index { fields, unique });
            }
            let validator = match c.get("validator") {
                None => None,
                Some(Bson::Document(v)) => {
                    no_operators(v)?;
                    Some(v.clone())
                }
                Some(_) => return Err(bad(format!("{name}: a validator is an object"))),
            };
            out.push(Collection {
                name: name.to_owned(),
                indexes,
                validator,
            });
        }
        Ok(out)
    }

    /// A JSON schema has no operators of Mongo's own (`$where`, `$expr`).
    fn no_operators(document: &Document) -> Result<(), DbError> {
        for (key, value) in document {
            if key.starts_with('$') {
                return Err(bad(format!("the key {key:?} in a validator")));
            }
            match value {
                Bson::Document(inner) => no_operators(inner)?,
                Bson::Array(items) => {
                    for item in items {
                        if let Bson::Document(inner) = item {
                            no_operators(inner)?;
                        }
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }

    /// Objects, lists, text, whole numbers, `true`, `false` and `null`: what `mongo.json` has.
    struct Json<'a> {
        text: &'a [u8],
        at: usize,
    }

    impl Json<'_> {
        fn space(&mut self) {
            while self.text.get(self.at).is_some_and(u8::is_ascii_whitespace) {
                self.at += 1;
            }
        }

        fn eat(&mut self, byte: u8) -> bool {
            self.space();
            if self.text.get(self.at) == Some(&byte) {
                self.at += 1;
                true
            } else {
                false
            }
        }

        fn expect(&mut self, byte: u8) -> Result<(), DbError> {
            if self.eat(byte) {
                Ok(())
            } else {
                Err(bad(format!(
                    "expected '{}' at byte {}",
                    byte as char, self.at
                )))
            }
        }

        fn value(&mut self) -> Result<Bson, DbError> {
            self.space();
            match self.text.get(self.at) {
                Some(b'{') => {
                    self.at += 1;
                    let mut out = Document::new();
                    if self.eat(b'}') {
                        return Ok(Bson::Document(out));
                    }
                    loop {
                        self.space();
                        let key = self.string()?;
                        self.expect(b':')?;
                        let value = self.value()?;
                        out.insert(key, value);
                        if self.eat(b'}') {
                            return Ok(Bson::Document(out));
                        }
                        self.expect(b',')?;
                    }
                }
                Some(b'[') => {
                    self.at += 1;
                    let mut out = Vec::new();
                    if self.eat(b']') {
                        return Ok(Bson::Array(out));
                    }
                    loop {
                        out.push(self.value()?);
                        if self.eat(b']') {
                            return Ok(Bson::Array(out));
                        }
                        self.expect(b',')?;
                    }
                }
                Some(b'"') => Ok(Bson::String(self.string()?)),
                Some(b't') if self.text[self.at..].starts_with(b"true") => {
                    self.at += 4;
                    Ok(Bson::Boolean(true))
                }
                Some(b'f') if self.text[self.at..].starts_with(b"false") => {
                    self.at += 5;
                    Ok(Bson::Boolean(false))
                }
                Some(b'n') if self.text[self.at..].starts_with(b"null") => {
                    self.at += 4;
                    Ok(Bson::Null)
                }
                Some(b'-' | b'0'..=b'9') => {
                    let start = self.at;
                    self.at += 1;
                    while self.text.get(self.at).is_some_and(u8::is_ascii_digit) {
                        self.at += 1;
                    }
                    std::str::from_utf8(&self.text[start..self.at])
                        .ok()
                        .and_then(|n| n.parse::<i64>().ok())
                        .map(Bson::Int64)
                        .ok_or_else(|| bad(format!("a number at byte {start}")))
                }
                _ => Err(bad(format!("unexpected text at byte {}", self.at))),
            }
        }

        /// Text without escapes: punk writes names without them.
        fn string(&mut self) -> Result<String, DbError> {
            if self.text.get(self.at) != Some(&b'"') {
                return Err(bad(format!("expected text at byte {}", self.at)));
            }
            let start = self.at + 1;
            let end = self.text[start..]
                .iter()
                .position(|&b| b == b'"' || b == b'\\')
                .map(|n| start + n)
                .ok_or_else(|| bad("text without its end"))?;
            if self.text[end] == b'\\' {
                return Err(bad(format!("an escape at byte {end}")));
            }
            self.at = end + 1;
            String::from_utf8(self.text[start..end].to_vec())
                .map_err(|_| bad("text that isn't UTF-8"))
        }
    }
}

#[cfg(test)]
mod tests;

/// Whether the server is this machine: `localhost`, a loopback address or a Unix socket.
fn is_local(address: &ServerAddress) -> bool {
    match address {
        ServerAddress::Tcp { host, .. } => {
            host == "localhost"
                || host
                    .trim_start_matches('[')
                    .trim_end_matches(']')
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|ip| ip.is_loopback())
        }
        _ => true,
    }
}
