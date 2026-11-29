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
use std::sync::Mutex;
use std::time::Duration;

use ambit_lockdown::{Grant, Grants};
pub use mongodb::bson;
use mongodb::bson::{Bson, Document, doc};
use mongodb::error::{ErrorKind, WriteFailure};
use mongodb::options::{ClientOptions, ServerAddress, Tls, TlsOptions};
use mongodb::sync::{Client, ClientSession, Database};
use punk_server::{
    Accumulator, Change, Comparison, DbError, Doc, Documents, DocumentsTransaction, Filter, Order,
    Search, Stage,
};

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
        let mut options = ClientOptions::parse(uri)
            .run()
            .map_err(|e| DbError::new("2", format!("bad connection string: {e}")))?;
        options
            .server_selection_timeout
            .get_or_insert(Duration::from_secs(5));
        options
            .connect_timeout
            .get_or_insert(Duration::from_secs(5));
        options.app_name.get_or_insert_with(|| "punk".to_owned());
        if options.tls.is_none() && !options.hosts.iter().all(is_local) {
            options.tls = Some(Tls::Enabled(TlsOptions::default()));
        }
        let srv = uri.starts_with("mongodb+srv://");
        let tls = srv || matches!(options.tls, Some(Tls::Enabled(_)));
        let hosts = options.hosts.clone();
        let client = Client::with_options(options).map_err(mongo_error)?;
        Ok(Self {
            database: client.database(database),
            client,
            allowed: HashMap::new(),
            hosts,
            srv,
            tls,
        })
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

    /// The collection as the driver gives it, for the wiring and for tests (indexes, setup,
    /// checks): not limited to what the app may do.
    pub fn collection(&self, name: &str) -> mongodb::sync::Collection<Document> {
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
        self.collection(collection)
            .create_index(index)
            .run()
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
        let existing = self
            .database
            .list_collection_names()
            .run()
            .map_err(mongo_error)?;
        for collection in &schema {
            if !existing.contains(&collection.name) {
                match self.database.create_collection(&collection.name).run() {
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
        let validators: HashMap<String, Option<Document>> = self
            .database
            .list_collections()
            .run()
            .map_err(mongo_error)?
            .map(|spec| {
                spec.map(|spec| {
                    let validator = spec.options.validator;
                    (spec.name, validator)
                })
            })
            .collect::<Result<_, _>>()
            .map_err(mongo_error)?;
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
                    .run()
                    .map_err(mongo_error)?;
                tracing::info!(collection = name, "validator set");
            }
            let coll = self.collection(name);
            let declared: &[schema::Index] = declared.map(|c| c.indexes.as_slice()).unwrap_or(&[]);
            let indexes: Vec<mongodb::IndexModel> = coll
                .list_indexes()
                .run()
                .map_err(mongo_error)?
                .collect::<Result<_, _>>()
                .map_err(mongo_error)?;
            for index in &indexes {
                let Some(have) = index.options.as_ref().and_then(|o| o.name.clone()) else {
                    continue;
                };
                if have.starts_with("punk_") && !declared.iter().any(|d| d.name() == have) {
                    coll.drop_index(&have).run().map_err(mongo_error)?;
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
                coll.create_index(model).run().map_err(mongo_error)?;
                tracing::info!(collection = name, index = want.name(), "index made");
            }
        }
        Ok(())
    }

    fn may(
        &self,
        collection: &str,
        write: bool,
    ) -> Result<mongodb::sync::Collection<Document>, DbError> {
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
        let mut find = coll.find(filter_doc(&search.filter)?).skip(search.skip);
        if !search.sort.is_empty() {
            find = find.sort(sort_doc(&search.sort));
        }
        if let Some(limit) = search.limit {
            find = find.limit(i64::try_from(limit).unwrap_or(i64::MAX));
        }
        let mut found = Vec::new();
        match session {
            None => {
                for document in find.run().map_err(mongo_error)? {
                    found.push(from_document(document.map_err(mongo_error)?));
                }
            }
            Some(session) => {
                let mut cursor = find.session(&mut *session).run().map_err(mongo_error)?;
                for document in cursor.iter(session) {
                    found.push(from_document(document.map_err(mongo_error)?));
                }
            }
        }
        Ok(found)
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
        let aggregate = coll.aggregate(pipeline);
        let mut found = Vec::new();
        match session {
            None => {
                for document in aggregate.run().map_err(mongo_error)? {
                    found.push(document.map_err(mongo_error)?);
                }
            }
            Some(session) => {
                let mut cursor = aggregate
                    .session(&mut *session)
                    .run()
                    .map_err(mongo_error)?;
                for document in cursor.iter(session) {
                    found.push(document.map_err(mongo_error)?);
                }
            }
        }
        Ok(found)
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
        let mut count = coll.count_documents(filter_doc(&search.filter)?);
        if search.skip > 0 {
            count = count.skip(search.skip);
        }
        if let Some(limit) = search.limit {
            count = count.limit(limit);
        }
        match session {
            None => count.run(),
            Some(session) => count.session(session).run(),
        }
        .map_err(mongo_error)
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
        let insert = coll.insert_one(document);
        match session {
            None => insert.run(),
            Some(session) => insert.session(session).run(),
        }
        .map(|_| ())
        .map_err(mongo_error)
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
            let count = coll.count_documents(filter);
            return match session {
                None => count.run(),
                Some(session) => count.session(session).run(),
            }
            .map_err(mongo_error);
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
        let update = coll.update_many(filter, update);
        match session {
            None => update.run(),
            Some(session) => update.session(session).run(),
        }
        .map(|result| result.matched_count)
        .map_err(mongo_error)
    }

    fn delete_in(
        &self,
        session: Option<&mut ClientSession>,
        collection: &str,
        filter: &Filter,
    ) -> Result<u64, DbError> {
        let coll = self.may(collection, true)?;
        let delete = coll.delete_many(filter_doc(filter)?);
        match session {
            None => delete.run(),
            Some(session) => delete.session(session).run(),
        }
        .map(|result| result.deleted_count)
        .map_err(mongo_error)
    }
}

impl Documents for Mongo {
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
        let mut session = self.client.start_session().run().map_err(mongo_error)?;
        session.start_transaction().run().map_err(mongo_error)?;
        Ok(Box::new(MongoTransaction {
            mongo: self.clone(),
            session: Mutex::new(session),
        }))
    }
}

/// The transaction of `Mongo.transaction!`: the operations run in its session.
struct MongoTransaction {
    mongo: Mongo,
    session: Mutex<ClientSession>,
}

impl MongoTransaction {
    fn with<R>(&self, f: impl FnOnce(&mut ClientSession) -> R) -> R {
        let mut session = self
            .session
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        f(&mut session)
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
        let mut session = self
            .session
            .into_inner()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        session.commit_transaction().run().map_err(mongo_error)
    }

    fn rollback(self: Box<Self>) -> Result<(), DbError> {
        let mut session = self
            .session
            .into_inner()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        session.abort_transaction().run().map_err(mongo_error)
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
        mongo.database.drop().run().unwrap();
        for (collection, access) in collections {
            mongo = mongo.allow(collection, *access);
        }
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
