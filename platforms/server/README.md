# punk-lang server platform

The platform for punk HTTP servers. Its host is written in Rust, on
[ambit](https://github.com/eelcoh/ambit)'s `server` platform and capabilities.
ambit owns the listener, worker pool, and HTTP parser limits. A full queue
answers 503. The punk host applies app-specific limits before and during the
handler call.

```
app [Settings, main] { Platform: platform "server" }

import Platform.Http as Http exposing [Request, Response]
import Platform.Config as Config

main =
    { settings = settings, handle! = handle! }

type alias Settings =
    {}

settings : Config.Decoder Settings
settings =
    Config.succeed {}

handle! : Settings -> Request => Response
handle! _ req =
    case toRoute req of
        Just Hello -> Http.json 200 "\"hello\""
        Nothing -> Http.problem 404 "not found"

type Route
    = Hello

toRoute : Request -> Maybe Route
toRoute req =
    case (Http.method req, Http.segments req) of
        (Get, ["hello"]) -> Just Hello
        _ -> Nothing

expect toRoute (Http.request Get "/hello") == Just Hello
```

| Module | Functions |
|--------|-----------|
| `Http` | the types `Request` (`method`, `path`, `query`, `headers`, `body : List U8`) and `Response` (`status : U16`, `headers`, `body : List U8`); for routing `method : Request -> Method` (`Get`, `Head`, `Post`, `Put`, `Patch`, `Delete`, `Options`, `Other Str`), `segments : Request -> List Str` (the parts of the path, percent-decoded), `header : Str -> Request -> Maybe Str` (a header, the name in any case), and `request : Method -> Str -> Request` for tests |
| `Need` | opaque request requirements. `custom` wraps a request check and `body` reads UTF-8 and parses it, replying with a 400 problem on failure |
| `Http` response helpers | `with!`, `with2!`, `with3!` run needs in order, then pass typed values to the handler. `recover!` maps handler errors at the request boundary. `json`, `problem` and `noContent` construct responses |
| `Kv` | `get! : Str => Result (Maybe Str) [KvErr Str]`, `put! key value`, `delete! key` (both `Result {} [KvErr Str]`) |
| `Clock` | `now! : () => I64` (milliseconds since 1970) |
| `Time` | as Elm's `Time`: the type `Posix` (a moment, in milliseconds since 1970 UTC), `now! : () => Posix`, `posixToMillis`, `millisToPosix`, `toIso8601 : Posix -> Str` (`"2026-11-24T12:14:20.123Z"`) and `fromIso8601 : Str -> Maybe Posix` (`Z` or an offset) |
| `Uuid` | the type `Uuid`: `generate! : () => Uuid` (version 7: ids made later sort later), `toString` (lowercase `8-4-4-4-12`), `fromString : Str -> Maybe Uuid` (either case, with or without dashes) |
| `Random` | `u64! : () => U64` |
| `Config` | decoders for startup arguments (`arguments`) and settings (as Elm's `Json.Decode`): `text "BASE_URL"`, `int`, `bool`, `secret`; `withDefault`, `maybe`; `map` to `map6`, `succeed`, `fail`, `andThen`; `decode decoder [("NAME", "value")]` and `decodeWithArgs decoder args settings` for tests |
| `Secret` | a password, key or token, from `Config.secret`: it can't become text (`Str.inspect` shows `<secret>`). `matches : Str -> Secret -> Bool` compares in constant time; `fromText` for tests |
| `Log` | `info!`, `warn!`, `error! : Str => {}` |
| `Postgres` | `rows! : Row.Decoder a -> Sql.Query => Result (List a) _`, `row!` (at most one row: `Maybe a`), `execute! : Sql.Query => Result U64 _` (rows changed) |
| `Sql` | `query : Str -> List Sql.Param -> Sql.Query` (the SQL is a literal, rule P301), parameters `text`, `int`, `float`, `bool`, `posix`, `uuid`, `dec`, `json` (JSON text), `null`, `nullable` |
| `Db` | the query language: `table` declarations and pipelines (`links \|> Db.filter f \|> Db.first`), `run! : Db.Query a => Result a _`, `toSql` |
| `Row` | decoders as Elm's `Json.Decode`: `field "url" Row.text`, columns `int`, `float`, `text`, `bool`, `posix`, `uuid`, `dec`, `json` (its text), `nullable`, `mapColumn`, `tryColumn` (`Row.tryColumn Value.parse Row.json`); `map` to `map5`, `succeed`, `fail`, `andThen` |
| `Mongo` | `collection "links"`, searches `find filter`, `sortBy`, `sortByDescending`, `drop`, `take`, run with `all! decoder`, `first! decoder`, `count!`; `insert! document`, `insertIfNew!`, `update! filter changes`, `delete! filter`; `transaction! (fn _ = ...)`; aggregations with `lookup "person" { from, localField, foreignField }` and `group "owner" [("links", count), ("visits", sum "visits")]`; indexes with `index ["field"]`, `unique ["field"]`, a validator with `validate decoder` |
| `Bson` | values for documents, as Elm's `Json.Encode`: `text`, `int`, `float`, `bool`, `null`, `nullable`, `list`, `object [("url", Bson.text url)]`, `objectId`, `time` (a `Posix`) |
| `Doc` | decoders for documents, as Elm's `Json.Decode`: `field "url" Doc.text`, `optionalField`, `int`, `float`, `text`, `bool`, `objectId`, `time` (a `Posix`), `list`, `nullable`, `map` to `map5`, `andThen`, `oneOf`, `succeed`, `fail`, `decode` |
| `Filter` | `equals`, `notEquals`, `lessThan`, `atMost`, `greaterThan`, `atLeast`, `oneOf`, `exists`, `missing` (each `"field" value`), `all [..]`, `any [..]`, `everything` |
| `Update` | `set "field" value`, `unset "field"`, `increment "field" n` |
| `Sim` | for the app's `expect!` tests and `simulations` (tests in punk, see Tests in punk below): `request!`, `together!` (requests at the same time), `advance!` (the clock), `down!`/`up!` (`KvStore`, `KvWrites`, `Database`, `Documents`), `equal!`, `check!`, `migrate!` and `sql!` (rows from before a migration), `signedToken!` (an HS256 token), `seed!` |

The example app is ambit's link shortener: `examples/shortener/`, and
the same app with its links in Postgres: `examples/shortener-postgres/`,
and in Mongo: `examples/shortener-mongo/`.


## Host probes

The host reserves `/livez` and `/readyz` before the app router. Both return
an empty body: liveness is 200 while the listener answers, and readiness
is 503 during startup, then 200 when settings and secrets are loaded,
migrations are complete, and every declared database answers a ping.
Database failures make readiness 503; recovery restores 200 without a
restart. Results are shared across workers for one second, including
failures, so probe bursts do not flood the database. While startup is
pending, all app paths return an empty 503. Startup errors still terminate
the process with the original error.

Change the paths in `punk.toml`, then run `punk check --schema` and rebuild:

```toml
[server]
liveness = "/health/live"
readiness = "/health/ready"
```

Paths must differ and be absolute, without escapes, empty segments, query
or fragment. `punk check` reports P507 for explicit literal route patterns
or path comparisons that collide. Dynamic routes and catch-all branches
are allowed, but never receive the host's reserved paths. The same probes
work in containers and on Hermit. Configure the orchestrator's HTTP probes;
the distroless image has no shell or HTTP client for a Docker HEALTHCHECK.

## Postgres: tables and queries

A table is declared in punk, with the type of its rows, its key and who may
do what with its rows. Queries are pipelines from the table, as in Acadia;
punk compiles each one to one SQL statement with parameters (no ORM, no
N+1), and the rows to the query's type:

```
import Platform.Db as Db

type alias Link =
    { id : Str
    , url : Str
    , created : Int
    }

table links : Link
    key id
    read everyone
    insert everyone
    update nobody
    delete nobody

findLink : Str -> Db.Query (Maybe Link)
findLink id =
    links
        |> Db.filter (fn link = link.id == id)
        |> Db.first

-- SELECT id, url, created FROM links WHERE id = $1 LIMIT 1
```

- **Steps.** In this order: `Db.join users (fn l u = l.owner == u.id)`
  or `Db.leftJoin`, `Db.filter` (several are joined with AND), `Db.groupBy`,
  `Db.sortBy` and
  `Db.sortByDescending` (the last one decides first, as with `List.sortBy`),
  `Db.drop n` (`OFFSET`), `Db.take n` (`LIMIT`) and at most one `Db.map`
  (`.url`, or a record `{ url = l.url, later = l.created + 10 }`), then one
  of `Db.all`, `Db.first`, `Db.update (fn l = { l | url = new })` or
  `Db.delete` (these two take only filters). After a join each function
  takes a row of each table (`fn link user = ...`), the query is still one
  statement (`FROM links t0 JOIN users t1 ON ...`), and it ends in a `map`
  that names what it gives. `Db.insert row links` and `Db.insertIfNew row links` (`ON
  CONFLICT DO NOTHING`) add a row. `Db.run!` runs a `Db.Query a`; the
  changing ones give the number of rows changed. `Db.runAs! user query`
  runs it as the user, for the tables whose policies look at the user.
- **Left joins and groups.** After `Db.leftJoin people (fn n p = ...)`
  the person is a `Maybe` (`LEFT JOIN`): take a column with
  `Maybe.map .name p`, or test `p == Nothing` (`IS NULL`). After
  `Db.groupBy .owner` the functions take the key and the rows of a group
  (`GROUP BY`), and the `map` names what each group gives:
  `Db.map (fn owner rows = { owner, n = Db.count rows, total = Db.sum .amount rows })`,
  with `Db.count`, `Db.sum`, `Db.min`, `Db.max` and `Db.avg`. A `Db.filter`
  after the `groupBy` keeps groups (`HAVING`):
  `Db.filter (fn _ rows = Db.count rows >= 2)`. A join groups too: the key
  takes a row of each table (`Db.groupBy (fn _ person = person.name)`), and
  so do the functions of the aggregates (`Db.max (fn note _ = note.body) rows`).
  `examples/notes` has both in `busyWriters`.
- **Column types.** A column is a `Str`, `Int`, `Float`, `Bool`, `Posix`
  (`Time`), `Uuid`, `Dec` or `Value` (JSON, from the `json` package), or a
  `Maybe` of one when it can be empty. A type of
  the program with one tag that holds one of these is a column too, and
  the right one for ids:

  ```
  type LinkId = LinkId Uuid

  type alias Link =
      { id : LinkId
      , owner : UserId
      , created : Posix
      }
  ```

  The database stores what it holds (`uuid`), so wrapping a column in a
  type of its own needs no migration; in queries it only meets values of
  its own type (`link.id == LinkId "x"`, not `link.id == "x"`, P403), so an
  owner can't be taken for a link. A `Posix` column can be compared and
  sorted on in a query; in a migration or policy a constant time is
  `Time.millisToPosix 0`.

  A `Dec` is an exact decimal (`numeric`), for money and the like: sums and
  averages of it stay `Dec`, and it reads and writes JSON with `D.dec` and
  `E.dec`. A `Value` is JSON as it came (`jsonb`), for data whose shape the
  table doesn't fix: it needs `import Json.Value` next to the table, a query
  only tests it against `Nothing` (it has no order or equality in SQL), and
  you decode it after the query with `D.decodeValue`. Postgres keeps `jsonb`
  objects with their keys in its own order (shorter keys first).
- **Checked by the compiler, without a database.** A column the table
  doesn't have, a literal of the wrong type and a comparison of a `Str` with
  an `Int` are errors with a code (P403); a function the database can't run
  (your own function, `String.startsWith`) is P402. A value from outside the
  query becomes a parameter typed by the column it meets (`Db.param_text`),
  so Roc's type checker catches a variable of the wrong type.
- **A policy per table, kept by the database.** A table says who may read,
  insert, update and delete; without all four it doesn't compile (P401), and
  a query that does what a `nobody` forbids is P404. A policy is `everyone`,
  `nobody`, or a function of the user and the row:

  ```
  table notes : Note
      key id
      read fn user note = note.public || note.owner == user.id
      insert fn user note = note.owner == user.id
      update fn user note = note.owner == user.id
      delete nobody
  ```

  Each becomes a Postgres row-level security policy (`ENABLE` and `FORCE
  ROW LEVEL SECURITY`, `CREATE POLICY ... USING (owner = <the user>)`), so the
  database keeps to it for every query, also SQL by hand. `nobody` gets no
  policy, so no row. The fields of the user go to the database as settings
  of the query's transaction (`punk.user_id`); `Db.runAs! user query` gives
  them, `Db.run!` gives none, and then a policy that compares with the user
  is not true. A row a policy refuses to insert or keep is error `42501`.
  The fields of the user get their type from the column they meet.
- **A role that keeps to the policies.** The app connects as a role of its
  own: `Postgres::new` refuses a superuser or a role with `BYPASSRLS`, which
  skip row-level security. The wiring makes the tables with `Owner` (a role
  that owns them) and lets the app's role use only its declared tables and
  operations with `Owner::grant_from_capabilities`; `examples/notes` shows it,
  and `punk_server_postgres::testing` sets up both roles for tests.
- **Tables in a module of their own.** A module can declare tables and
  expose them like values; a module that imports it starts queries from
  them as from its own:

  ```
  module Tables exposing (UserId(..), Note, notes)

  table notes : Note
      ...

  -- in the app
  import Tables exposing (UserId(..), Note, notes)

  readable = notes |> Db.all          -- or Tables.notes
  ```

  The app's `schema.sql` holds every table of the program: its own and
  those of the modules it imports, at any depth. So the app checks them
  (P405) and `punk check --schema app.punk` writes their versions; a
  `migrate` stays next to the table it migrates, in the module, and an
  error about it points at the import. `examples/notes` keeps its tables in
  `Tables.punk`.
- **The schema comes from the program, with verified migrations.**
  `schema.sql` next to the app is a history of versions, which `punk check
  --schema app.punk` writes (`Str` is `text`, `Int` `bigint`, `Float`
  `double precision`, `Bool` `boolean`, `Posix` `timestamptz`, `Uuid`
  `uuid`, `Dec` `numeric`, `Value` `jsonb`, `Maybe` nullable, the key `PRIMARY KEY`). Each version records the tables as they were. When the tables in
  the program differ from the last version, the program doesn't compile
  (P405) until `punk check --schema` has added a version. A new table, a new
  `Maybe` column or a new policy needs nothing else; any other change of a
  table needs a migration, a function from the old row to the new one:

  ```
  migrate notes
      fn old = { old | body = old.text, pinned = False }
  ```

  `body = old.text` is a rename; another value (`False`, `old.created +
  10`, the same expressions as in a query, without values from outside) is
  computed in the database for the rows there are; an old column the new row
  doesn't take is dropped. `punk check --schema` says what the new version
  does. Once it is in `schema.sql`, remove the `migrate` (P405 says so). The
  wiring applies the versions with `Owner::migrate`: each once, in order, in a
  transaction of its own, recorded in the table `punk_schema`; a version that
  changed after it was applied is an error. `examples/notes` has two
  versions.

  A table with a new name says where it came from, with a function below it
  when its columns change too; a table that goes, with its rows, says so:

  ```
  migrate links from urls
  remove table visits
  ```

  `migrate links from urls` is `ALTER TABLE urls RENAME TO links` (its
  policies get the new name). A table that is gone from the program without
  either line doesn't compile, so a rename never drops the rows by accident.
  Both lines go once the version is in `schema.sql`.
- **Transactions.** `Db.transaction! (fn _ = ...)` runs a function of
  queries in one transaction, on one connection: `Ok` commits it, `Err`
  rolls it back. `Db.transactionAs! user (fn _ = ...)` gives it the fields
  of the user, and its queries run as that user (`Db.runAs! user`; a query
  as someone else is error `25000`). Transactions don't nest (`25001`), and
  one the app leaves open rolls back at the end of the request. In the host
  it is `Database::begin`, which gives a `Transaction` (`run`, `commit`;
  dropping it rolls back). `examples/notes` pins one note per user this
  way.
- **SQL by hand stays.** Use `Sql.query` and `Row` for subqueries, `UNION`,
  and window functions.

## Postgres: SQL by hand

```
import Platform.Postgres as Postgres
import Platform.Sql as Sql
import Platform.Row as Row

type alias Link =
    { id : Str
    , url : Str
    , hits : Int
    }

table links : Link
    key id
    read everyone
    insert everyone
    update everyone
    delete nobody

type alias Visits = { url : Str, hits : Int }

visitsRow : Row.Decoder Visits
visitsRow =
    Row.map2 (fn url hits = { url, hits })
        (Row.field "url" Row.text)
        (Row.field "hits" Row.int)

busiest : Int -> Sql.Query
busiest n =
    Sql.query "SELECT url, hits FROM links WHERE hits > 0 ORDER BY hits DESC LIMIT $1" [Sql.int n]

top! : Int => Result (List Visits) _
top! n =
    Postgres.rows! visitsRow (busiest n)
```

- **No SQL from text.** A `Sql.Query` is SQL written in the program plus the
  values for its parameters. `Sql.Query` is opaque, so only `Sql.query` makes
  one, and punk only accepts a string literal without `${...}` as its SQL
  (rule P301): `Sql.query ("SELECT * FROM " ++ table) []` doesn't compile. A
  value from a request can only ever be a parameter.
- **Checked against the tables (P303).** The compiler reads the SQL against
  the module's `table` declarations, without a database: every table it
  names is declared (`table links : Link`), every column is one of theirs
  (`l.url`, or a bare `url` that only one table has), each parameter has the
  `Sql` type of the column it is compared with or goes into
  (`created > $1` wants `Sql.posix`, `INSERT INTO links (id, hits) VALUES
  ($1, $2)` wants `Sql.text` and `Sql.int`, `LIMIT $1` an `Sql.int`), a
  `Sql.null` only goes into a `Maybe` column, and the list gives exactly
  `$1` up to the last parameter. Columns of a `WITH` or a subquery, and a
  parameter with a cast (`$1::text`), are left to Postgres, which checks
  them when it prepares the query.
- **No changes to the session.** The policies read who the user is from
  punk's settings (`punk.user_id`), which only `Db.runAs!` sets, for one
  transaction. SQL that sets them itself or changes the role (`SET`,
  `RESET`, `DISCARD`, `DO`, `set_config`) doesn't compile (P303), and the
  host refuses it too (error `42501`): on a connection of the pool such a
  setting would outlive the request and make later queries run as that
  user.
- **Typed both ways.** The host prepares the SQL and checks each parameter
  against the type the statement wants (`Sql.int` for an `integer`, an `Int`
  that doesn't fit an `int4` is an error, not a wrapped number). A column is
  read as bool, int (`int2/4/8`), float (`float4/8`), text (`text`,
  `varchar`, `char`, `name`), time (`timestamptz`, `timestamp` as UTC),
  UUID, JSON (`json`/`jsonb` as text), or a decimal (`numeric`). For other
  types the error suggests a conversion in the SQL. The decoder checks each
  column's kind, so a row that doesn't fit is `RowErr "column \"created\":
  expected an int, got text"`, not a wrong value.
- **Errors are values.** `PgErr { code, message }` has Postgres's SQLSTATE
  (`23505` is a unique violation, `08000` is no connection); the shortener
  answers 503 for it and 500 for a `RowErr`.
- **A capability.** The wiring opens the database and hands it to the app
  (`App::with_database`); the app never sees the connection string, and an
  app without one gets `PgErr { code = "08000", .. }` for every query.
- **What the query language makes.** The compiler makes a `Db.Query` from
  the table's type. It contains typed parameters, a row decoder, and an IR
  encoding for the query shapes the renderer supports.

The database itself is the crate `postgres/` (`punk-server-postgres`), for
the wiring on Linux and macOS:

```rust
let owner = punk_server_postgres::Owner::connect(&std::env::var("DATABASE_OWNER_URL")?)?;
owner.migrate(include_str!("../../schema.sql"))?;                    // the app's tables, at their last version
owner.grant_from_capabilities("app", CAPABILITIES)?;                 // only the tables and ops in capabilities.json
drop(owner);
let database = punk_server_postgres::Postgres::new(&std::env::var("DATABASE_URL")?, 8)?;
Lockdown::new().allow(&database) ...                                 // its port (and the resolver for a name)
let app = punk_server::App::new(clock, random, kv, settings)?
    .with_database(database)?
    .with_capabilities_json(CAPABILITIES)?;
```

Pass the manifest and install the database in either order, including in
deployments with grants set up separately. The Postgres capability validates
and renders every query IR as soon as it has the manifest. Invalid IR stops
startup with `P0502`. Requests look up the resulting SQL in the app's cache.
Hand-wired hosts must call `with_capabilities_json` with the generated
manifest to execute compiled query IR.
Run `punk check --schema` after changing a query so the next build includes
its IR in `capabilities.json`. A stale manifest fails compilation with `P504`.
Use the pure `Db.toSql query` in a test or log, or `punk review --queries
src/Main.punk` to see the rendered SQL for the app.

**TLS.** The connection string decides, as with libpq: `sslmode=disable`,
`prefer` or `require` (also `verify-ca` and `verify-full`). Without
`sslmode` a database on this machine (`localhost`, a loopback address, a
Unix socket) is `disable` (nothing crosses a network), and any other is
`require`: a connection over a network is not quietly without TLS. With TLS the server's certificate is
always checked, for its host name, also with `require` (where libpq checks
nothing): against Mozilla's list of authorities (built in, so it works in an
image without `/etc/ssl`), or only the authorities in the PEM file
`sslrootcert=<file>` names (a cloud's own, or yours), or only the
base64-encoded PEM certificate(s) in `DATABASE_CA` (runtime env var on Linux
and containers via `Postgres::new_with_ca` / `Owner::connect_with_ca`; on
Hermit, embedded into the unikernel image at build time from `DATABASE_CA` or
`ca.pem` next to `punk.toml` via `Postgres::new_with_ca_pem` /
`Owner::connect_with_ca_pem`, see [ADR 0019](../../docs/adr/0019-hermit-database-ca.md)).
Setting `sslrootcert` or a custom CA replaces the bundled roots rather than
adding to them, and setting both is a startup error. `sslrootcert` is read
when the pool is made, before the lockdown.

**Client certificates (mTLS).** On Linux and in containers, configure a PEM
certificate chain and private key for both `DATABASE_URL` (app role) and
`DATABASE_OWNER_URL` (owner role). Set `sslcert=<file>&sslkey=<file>` in
each URL to use separate files per role, or set `DATABASE_CLIENT_CERT` and
`DATABASE_CLIENT_KEY` to base64-encoded PEM to share an identity. A shared
certificate must be authorized for both roles by Postgres. Mount file-based
credentials read-only in a container. Supplying an environment value and a
URL parameter for the same credential, or supplying only half of a pair,
fails at startup. The credentials are read before lockdown. With an identity
configured, TLS is required even for loopback connections. Set `sslmode`
to `require`, `verify-ca` or `verify-full`, or leave it unset. Configure
the server CA independently when needed. A Hermit image has no files, so
there it takes only `DATABASE_CLIENT_CERT` and `DATABASE_CLIENT_KEY`, and
both come through the secret channel (`unikernel.sh` passes them on), never
on the kernel command line ([ADR 0026](../../docs/adr/0026-hermit-secret-channel.md),
[#195](https://github.com/eelcoh/punk/issues/195)).

It is a pool of at most `max` connections: a query takes a free one, or
opens one, or waits up to 5 seconds (then `PgErr { code = "53300" }`). A
broken connection is dropped and the next query opens a new one, so the app
recovers by itself when the database comes back. Each connection prepares a
statement once and keeps it. `options=-c statement_timeout=5s` in the
connection string limits how long a query may take.

## Mongo

Documents in collections, written and read as Elm writes and reads JSON:

```
import Platform.Mongo as Mongo
import Platform.Bson as Bson
import Platform.Doc as Doc
import Platform.Filter as Filter
import Platform.Update as Update

links : Mongo.Collection
links =
    Mongo.collection "links"

linkDecoder : Doc.Decoder Link
linkDecoder =
    Doc.map3 (fn id url created = { id, url, created })
        (Doc.field "_id" Doc.text)
        (Doc.field "url" Doc.text)
        (Doc.field "created" Doc.int)

linkDocument : Link -> Bson.Value
linkDocument link =
    Bson.object
        [ ("_id", Bson.text link.id)
        , ("url", Bson.text link.url)
        , ("created", Bson.int link.created)
        ]

recent! : Int => Result (List Link) _
recent! since =
    links
        |> Mongo.find (Filter.atLeast "created" (Bson.int since))
        |> Mongo.sortByDescending "created"
        |> Mongo.take 20
        |> Mongo.all! linkDecoder

visit! : Str => Result Int _
visit! id =
    Mongo.update! (Filter.equals "_id" (Bson.text id)) [Update.increment "visits" 1] links
```

- **No query from text, no operator from a value.** A Mongo query is a
  document in which keys like `$ne` and `$where` are operators, so a value
  from a request that is an object (`{"$ne": ""}`) can turn a lookup into
  "any document": the classic NoSQL injection. Here the app never writes a
  query document. `Filter` and `Update` say what to compare and change, and
  the host writes the operators (`$eq`, `$in`, `$set`, `$inc`, ...) itself,
  with the value as data under `$eq`. A key that starts with `$` is refused
  anywhere in a value (error "2"), and there is no `$where` or other
  JavaScript.
- **Names in the program.** The name of a collection (`Mongo.collection`)
  and of a field (`Filter.*`, `Update.*`, `Mongo.sortBy`) is a string
  literal, not empty and not starting with `$` (rule P302), as the SQL of
  `Sql.query` is (P301): a request can't choose which collection a query
  reads or which field it compares. `"address.city"` names a field of an
  object in the document.
- **Typed both ways.** A `Bson.Value` is made only by `Bson`'s functions; an
  `Int` is stored as an int64, a `time` as Mongo's date. A decoder checks
  each field it reads (int32 and int64 are both `Doc.int`), so a document
  that doesn't fit is `DocErr "document 1: field \"created\": expected an
  int, got text"`, not a wrong value. A missing field is an error, unless the
  decoder says `Doc.optionalField`; a type punk doesn't read (a binary, a
  decimal) is an error that says so.
- **Errors are values.** `MongoErr { code, message }` has Mongo's error code
  as text: "11000" is a duplicate key, "121" a document the collection's
  validator refuses, "13" a collection the app may not use, "6" no server.
  `Mongo.insertIfNew!` gives `False` instead of "11000". The shortener
  answers 503 for a `MongoErr` and 500 for a `DocErr`.
- **Lookups and groups.** A search can take the documents of another
  collection with it, and group what it finds (an aggregation pipeline,
  which the host writes as it writes a filter):

  ```
  links
      |> Mongo.find Filter.everything
      |> Mongo.lookup "person" { from = people, localField = "owner", foreignField = "_id" }
      |> Mongo.group "url" [ ("links", Mongo.count), ("visits", Mongo.sum "visits") ]
      |> Mongo.sortByDescending "links"
      |> Mongo.all! urlStatsDecoder
  ```

  `Mongo.lookup` gives each document a new field, the list of documents of
  the other collection that match (`$lookup`); the wiring has to let the
  app read that collection ("13" otherwise). `Mongo.group` makes one
  document per value of the field, as its `_id`, with fields of
  `Mongo.count`, `Mongo.sum`, `Mongo.min`, `Mongo.max` and `Mongo.avg`
  (`$group`). The filter comes first, then the lookups and groups in their
  order, then `sortBy`, `drop` and `take`, which see the documents the
  stages made. Every name is written in the program (P302). The shortener's
  `GET /stats/urls` groups and `GET /removed/<id>` looks up.
- **Indexes and validators in the program.** A collection declares its
  indexes, and the decoder of its documents, at the top of a module (P304):

  ```
  links : Mongo.Collection
  links =
      Mongo.collection "links"
          |> Mongo.validate linkDecoder
          |> Mongo.index ["created"]
          |> Mongo.unique ["owner", "url"]
  ```

  punk reads the decoder (`Doc.field`, `Doc.optionalField`, `Doc.map` ..
  `Doc.map5`, `Doc.andThen`, `Doc.oneOf`, `Doc.list`, `Doc.nullable`, the
  leaf decoders and decoders defined at the top of that module) and makes the
  JSON schema of the documents it reads: the collection's validator. A
  document the app couldn't read back is refused when it is written (error
  "121"), from the app or from anyone else, instead of turning up later as
  a `DocErr`. A field the decoder doesn't read may be anything.

  `punk check --schema` writes all this to `mongo.json` next to the app (as
  it writes the tables to `schema.sql`), and the app doesn't compile while
  the two differ. The wiring applies the file when the server starts,
  `mongo.apply(MONGO_SCHEMA)?` with `include_str!("../../mongo.json")`: it
  makes the collections, indexes and validators that are missing, and drops
  the indexes (`punk_...`) and validators (titled `punk`) punk made that the
  program no longer declares. An index of its own (`_id`,
  `Mongo::unique_index`) stays, and counts when it has the same fields.
  Documents from before a validator stay as they are. The shortener
  validates `links` and `removed` with `linkDecoder` and has an index on
  `visits`.
- **Transactions.** `Mongo.transaction! (fn _ = ...)` runs a function of
  operations in one transaction: they see each other's changes, and the
  rest of the world sees them all when it gives `Ok`, none of them when it
  gives `Err`. A failed write ends Mongo's transaction (also the "11000" of
  `insertIfNew!`), so pass its error on. Mongo has transactions on a
  replica set only: one server started with `--replSet` is enough;
  elsewhere it is "20". Transactions don't nest ("20"), and one the app
  leaves open rolls back at the end of the request. The shortener's
  `DELETE /<id>` moves a link to the collection `removed` this way.
- **The collections are a capability.** The wiring says which collections
  the app may read and which it may change; any other is "13", whatever the
  database user may do. An app without a document database gets "6" for
  everything.

The database is the crate `mongo/` (`punk-server-mongo`, on the official
driver), for the wiring on Linux and macOS:

```rust
use punk_server_mongo::{Access, Mongo};

let mongo = Mongo::connect(&std::env::var("MONGO_URL")?, "shortener")?
    .allow("links", Access::ReadWrite);               // and no other collection
Lockdown::new().allow(&mongo) ...                     // its port (and the resolver for a name)
let app = punk_server::App::new(clock, random, kv, settings)?.with_documents(mongo);
```

**TLS** as the connection string says: `tls=true`, and `tlsCAFile=<file.pem>`
for an authority of the database's own (`mongodb+srv://` has TLS by itself).
Without `tls`, a server that isn't on this machine gets TLS anyway; `tls=false`
says it may go without, for a private network. The certificate is checked
against Mozilla's list (built in), or only the authorities in `tlsCAFile`.

The driver keeps a pool of connections and reconnects by itself; an
operation that finds no server within 5 seconds is "6" (set
`serverSelectionTimeoutMS` in the connection string for another limit).
`Mongo::apply` makes the indexes of the app's `mongo.json`, and
`Mongo::unique_index` one for the wiring itself; `_id` always has one. Tests use `punk_server_mongo::testing::database` (a fresh database on
`PUNK_TEST_MONGO`; for transactions a replica set, as CI has it:
`docker run -p 27017:27017 mongo:7 --replSet rs0`, then
`rs.initiate()` in `mongosh`, and
`PUNK_TEST_MONGO=mongodb://localhost:27017/?replicaSet=rs0`).

## Settings and secrets

An app says which settings it needs, and what type each one is, with a
decoder in Elm's style; the platform hands `handle!` the result:

```
app [Settings, main] { Platform: platform "server" }

import Platform.Http as Http exposing [Request, Response]
import Platform.Config as Config
import Platform.Secret as Secret

main =
    { settings = settings, handle! = handle! }

type alias Settings =
    { baseUrl : Str
    , ttlSeconds : Int
    , apiKey : Secret
    }

settings : Config.Decoder Settings
settings =
    Config.map3 (fn baseUrl ttlSeconds apiKey = { baseUrl, ttlSeconds, apiKey })
        (Config.text "BASE_URL")
        (Config.int "TTL_SECONDS" |> Config.withDefault 3600)
        (Config.secret "API_KEY")

handle! : Settings -> Request => Response
handle! config req = ...
```

The wiring gives the settings as names with text, `punk_server::Settings`,
usually from environment variables it names one by one:

```rust
let settings = punk_server::Settings::from_env(&["BASE_URL", "TTL_SECONDS", "API_KEY"]);
let app = punk_server::App::new(clock, random, kv, settings)?;
```

`App::new` runs the decoder once, before the server starts: settings that
don't fit are a `BadSettings` with one line per setting (`API_KEY is
missing`, `TTL_SECONDS should be a whole number, it is "soon"`), so a server
with a typo in its settings never takes a request. A secret's value is never
in such a message, and `Settings`' `Debug` shows only the names. For each
request the decoder runs again, on that request's thread (a value made by
the app is never shared between threads); that takes microseconds.

A `Secret` has no way back to text: there is no `Secret.toText`, `Log.info!`
takes a `Str`, and `Str.inspect` and `dbg` show `<secret>`. An app can only
compare a value with it (`Secret.matches token config.apiKey`, every byte, so
the time says nothing about where they differ) or hand it to the platform as
a key.

### Keys for JSON Web Tokens

`Config.signingKey "JWT_KEY"` reads an HMAC-SHA256 key: a `Secret` of at
least 32 bytes (RFC 7518 asks for the size of the hash), so a short or empty
key stops the server when it starts (`JWT_KEY should be a key of at least 32
bytes`, never the key or its length). Its bytes are the bytes of the text.

`Secret.verifyHmacSha256! input mac key` tells whether `mac` is the
HMAC-SHA256 of `input` with that key. The host computes it, with RustCrypto's
`hmac` and `sha2` (pure Rust, the versions the Postgres and Mongo drivers
already use), and compares in constant time: the key never reaches the app's
code, and punk has no crypto of its own. A key shorter than 32 bytes never
verifies anything, also when it didn't come from `Config.signingKey`.

That is the check of an HS256 token. The rest of a JWT is pure and lives in
a package (`Jwt.prepare` gives the `header.payload` bytes and the decoded
MAC, `Jwt.finish` reads the claims only when the MAC fits):

```
verifyToken! : Settings -> Int -> Str => Result Jwt.Identity Jwt.Error
verifyToken! settings now token =
    unchecked = try Jwt.prepare token
    { signingInput, mac } = Jwt.macInput unchecked
    verified = Secret.verifyHmacSha256! signingInput mac settings.jwtKey
    Jwt.finish settings.policy now verified unchecked
```

An app that issues its own tokens signs them with the same key.
`Secret.signHmacSha256! input key` is the 32-byte HMAC-SHA256 of `input`,
computed in the host with the same code as `Sim.signedToken!`; a key shorter
than 32 bytes gives an empty list. The jwt package (v0.2.0 and later) builds
the token around it, and a `Jwt.Grant` always has an expiry:

```
signToken! : Settings -> Jwt.Grant => Result Str Jwt.Error
signToken! settings grant =
    unsigned = try Jwt.unsigned settings.policy grant
    mac = Secret.signHmacSha256! (Jwt.toSign unsigned) settings.jwtKey
    Jwt.signed unsigned mac
```

## What the app can do

Only what the platform hands it, as in ambit: a clock, randomness, one
key-value store, one SQL database, one document database (the collections
the wiring allows), its settings and a log. There is no file, network,
process or environment access in the API, so a punk server app can't reach
anything else, whatever its code does. Which store, which clock and which
settings is up to the wiring, a few lines of Rust per app (like ambit's
`run-native`): the real ones in its `main`, the deterministic ones of
`ambit-server-sim` in its tests. The wiring of the shortener also locks the
whole process to its database file and its port (ambit's `Lockdown`: Landlock
and seccomp on Linux).

The response goes through the host before it is sent: a status outside 100 to
999 or a header name or value HTTP can't carry (a line break, for instance)
turns the response into a 500, so request data can't smuggle a header in. The
app never sees the connection.

A crash of the app (only possible through a bug: punk rejects `crash` outside
tests, P101) stops the server: it can't unwind through compiled punk, and
whatever runs the server starts it again.

## Host telemetry

New server hosts opt into OTLP/HTTP JSON with no `.punk` instrumentation:

```toml
[telemetry]
otlp = true
```

Run `punk check --schema`, then `punk run`, `punk build` or `punk test`.
The project commands, generated container builds and `unikernel.sh` select
the host's `otel` Cargo feature automatically. `punk new server` keeps it off.
The experimental prebuilt-host linker refuses telemetry; use the normal host
build. A direct Cargo build must select `--features otel`; a host built without
the declared feature refuses the build or startup instead of silently omitting export.

Set `OTEL_EXPORTER_OTLP_ENDPOINT` in the deployment. Missing/empty means no
exporter worker, no extra collector port and no request ID generation.
`OTEL_SERVICE_NAME` defaults to the project name. Native deployments can set
`OTEL_EXPORTER_OTLP_HEADERS` for authentication. Hermit obtains headers through
the startup secret bundle, never `-append`; `unikernel.sh` sends all telemetry
settings through that channel. These host-only names, also
`OTEL_TRACEPARENT_MODE` and `OTEL_ALLOW_PRIVATE_ENDPOINT`, must never appear in
the app's `SETTINGS`, even with telemetry off or an unset endpoint.

Public collectors require HTTPS. A private/loopback collector additionally
requires `OTEL_ALLOW_PRIVATE_ENDPOINT=true`; only there is HTTP allowed.
Metadata addresses and redirects are always refused, and invalid or blocked
configuration stops startup. The native exporter inherits only the resolved
collector port added to the existing main-thread lockdown. It starts after
that lockdown and flushes once after handlers drain, within a two-second
best-effort budget. Hermit uses the existing bounded post-drain callback.
On Linux the grant permits connections to any address on the collector's
port; the exporter pins the destination to the authorized collector address.

Incoming requests get host-generated IDs, correlated log IDs, request spans,
RED metrics and fixed trap categories. Configured liveness/readiness paths
produce neither spans nor RED samples. Valid incoming `traceparent` becomes a
link to a fresh root by default; trusted deployments can choose
`OTEL_TRACEPARENT_MODE=continue`. Raw paths, queries, bodies, arbitrary headers
and secrets are never telemetry attributes; metrics group routes under
`UNMATCHED`. The default scaffold logs a fixed request message, not raw paths.
Applications should follow the same privacy rule for their own log messages.

`capabilities.json` records `"telemetry": "otlp"` and `punk review` flags enabling
it as deployment-configured outbound egress, independently of app HTTP grants.
The feature alone cannot enable export without that declaration. See
[ADR 0031](../../docs/adr/0031-host-level-opentelemetry.md) and
[host startup details](host/telemetry-startup.md). Postgres queries produce
request child spans with a fixed operation and `punk.query.id`, also inside
transactions, never SQL or parameter values. See [query telemetry](host/telemetry-queries.md).
Mongo operations also produce request children, including inside transactions,
with fixed operation labels and no collection/filter/document data. Outbound
HTTP calls produce children with a bounded method, an allowed origin host/port,
the response status when present, and fixed failure categories. Their fresh
`traceparent` reaches the peer; app context headers cannot override it. See
[HTTP telemetry](host/telemetry-outbound.md). Hosted `Secret.verifyHmacSha256!`
checks increment `punk.secret.verifications` with only an `outcome` attribute
(`accepted` or `rejected`), without secret spans, names or values. Pure
`Secret.matches`, signing and secret reads are not counted; see
[verification metrics](host/telemetry-verification.md). Postgres/Mongo checkouts
also populate `punk.db.pool_wait_ms` with only the fixed backend label. These
backend-wide durations include connection establishment and failed attempts,
including startup/probe checkouts, but exclude query execution. See
[pool checkout metrics](host/telemetry-pools.md). The
[telemetry performance guide](host/telemetry-performance.md) records plain
and clock handler measurements for feature-off, endpoint-unset and active local
export, including individual median/p99, raw samples and measurement limits.
It does not establish a universal zero-cost guarantee.
Hosts from before v0.1.13 need a fresh `.punk/host` from `punk new`, preserving
reviewed app-specific changes; adding a Cargo feature to an old host is not
sufficient wiring.

## Building and testing an app

A server app isn't run with `punk app.punk`. `punk build` compiles it into an
archive (`output: Archive` in `main.roc`), and a small Rust crate next to the
app links that archive with this host and is the program:

```
examples/shortener/
    punk.toml               the project manifest
    src/
        Main.punk           the app
    .punk/
        capabilities.json   generated by punk check --schema
    .punk/host/
        Cargo.toml          depends on platforms/server/host and ambit
        build.rs            runs `punk build` on Main.punk, links libapp.a
        src/lib.rs          init(clock, random, kv, config): the app as an ambit Handler, with its settings
        src/main.rs         the wiring: native store, clock, randomness, lockdown, port
        src/hermit.rs       the wiring as a Hermit unikernel (ambit's hermit backend)
        tests/spec.rs       ambit's spec/tests/shortener.rs, copied unchanged
        acceptance.sh       ambit's black-box HTTP tests, native or hermit
```

```
zig build
cd examples/shortener
../../zig-out/bin/punk test  # ambit's spec against the punk app
../../zig-out/bin/punk run   # http://localhost:8080
```

`build.rs` uses `zig-out/bin/punk` of this repository, or the compiler named
by the `PUNK` environment variable.

### As a unikernel

The same app runs as a [Hermit](https://hermit-os.org) unikernel, on ambit's
hermit backend. For `x86_64-unknown-hermit`, `build.rs` compiles the app for
`x64v1elf` (freestanding x86-64 at the baseline CPU level: Hermit's QEMU CPU
model has no AVX), and `src/hermit.rs` does the wiring as ambit's
`run-hermit` does: an in-memory store (links are lost when the VM stops),
the hardware random generator, and port 8080 over virtio-net.

```
cargo build --release --target x86_64-unknown-hermit   # a 1.8 MB image
./acceptance.sh hermit      # boots it in QEMU and runs ambit's HTTP tests
```

Setup (the Rust std for Hermit, QEMU, the loader) as in
`platforms/cli/hermit/README.md`. Nothing has to be locked down: the image is
the whole machine, and the only way in is the port.

An app with Postgres runs as a unikernel too. The `--db postgres` scaffold writes
`.punk/host/src/hermit.rs` (the same wiring as `main.rs`, with the settings from
the kernel's command line) and `.punk/host/unikernel.sh`, which adds the Rust std
for Hermit when it isn't there, builds the image and boots it in QEMU, against
Postgres on the same computer (10.0.2.2 in QEMU's network) or the URLs in
`DATABASE_URL` and `DATABASE_OWNER_URL`. The Postgres driver and TLS need four
crates with a few changes for Hermit: `hermit/` has them, and why.
`test/hermit.sh` boots the tutorial's notes API that way and tries it over
HTTP (the `hermit` job of CI).

### As a container

`punk new server` writes a `Dockerfile` next to the app: a build on
`rust:<version>-slim-trixie` that installs the punk-lang release (checked
against its SHA256SUMS) and runs `cargo build --release` for
`<arch>-unknown-linux-musl`, and an image of only that static program on
`gcr.io/distroless/static-debian12:nonroot` (about 11 MB), with `HOST=0.0.0.0`.
The database runs elsewhere; the wiring reads `DATABASE_URL` and
`DATABASE_OWNER_URL`, with TLS as above. `docs/tutorial` (In a container) walks
through it. `--build-arg PUNK_ARCHIVE=<archive in the folder>` builds with a
punk that isn't released (from `tools/release/package.sh`).

#### On Cloud Run

The distroless image runs as `nonroot` with no shell and works with a read-only
root filesystem (`--read-only`). Verify the currently working Cloud Run
contract locally with `sh test/cloudrun-local.sh`.

- **Port.** Cloud Run sets `PORT`. The host wiring listens on `HOST=0.0.0.0`
  and `PORT` (default `8080`). `PORT` is owned by the host and is not passed to
  `.punk` code via `Config.int "PORT"` unless you list `"PORT"` in `SETTINGS`
  in `.punk/host/src/lib.rs`.
- **Environment and secrets.** Provide `DATABASE_OWNER_URL`, `DATABASE_URL`,
  optional `DATABASE_CA` (base64-encoded PEM) / client-cert variables, and any
  app settings listed in `SETTINGS` through Cloud Run environment variables and
  Secret Manager references.
- **Database (Cloud SQL).** Connect either over a **private IP with TLS**
  (`sslmode=verify-full`, plus `DATABASE_CA` or a mounted `sslrootcert` for
  Cloud SQL's CA) or over a **Cloud SQL Auth Proxy Unix socket**
  (`/cloudsql/<project>:<region>:<instance>/.s.PGSQL.<port>`): `impl Grants for
  Postgres` emits `Grant::UnixSocket` for the exact socket path (Landlock
  `AccessFs::ResolveUnix` on that single verified socket inode; other sockets
  stay denied, and directories or non-sockets are refused).
- **Probes.** Configure Cloud Run's **startup probe** on `/readyz` (503 until
  settings, secrets, migrations, and the database ping succeed) and its
  **liveness probe** on `/livez` (200 while the listener answers). Both are
  host-owned and return empty bodies.
- **Graceful shutdown (`SIGTERM`).** Native servers call
  `punk_server::shutdown::on_sigterm` (`pthread_sigmask` + `sigwait`) before
  spawning worker threads and run `ambit_server_native::serve_with_shutdown`
  with `DEFAULT_SHUTDOWN_DEADLINE` (8 s drain + 2 s headroom for `on_drain`
  inside Cloud Run's 10 s kill timeout). On `SIGTERM`, the server stops
  accepting, drains in-flight requests, runs `on_drain` (ready for `#331`'s
  telemetry flush), and exits `0`.
- **Known gap (pending).**
  - **Logs:** set `LOG_FORMAT=json` in the deployment. Current generated native
    hosts write one JSON object per stdout line, including startup and Lockdown
    warnings, with `severity` (`DEBUG`, `INFO`, `WARNING`, `ERROR`), `message`
    and RFC 3339 `time`. Plain text is the default (`LOG_FORMAT=plain`) and
    uses ANSI only on a terminal unless `NO_COLOR` is set. Both formats keep
    the existing `Log` sanitization and secret redaction. `LOG_FORMAT` belongs
    to the host; do not add it to application `SETTINGS`. Unknown values fail
    startup with a fixed error that does not echo the value. Older generated
    hosts need the current wiring as well as an updated `punk-server` crate.
    With OTel active, existing typed trace/span IDs also populate
    `logging.googleapis.com/trace`, `logging.googleapis.com/spanId` and
    `logging.googleapis.com/trace_sampled`; no ID or GCP project configuration
    is invented. The trace field contains only the bare 32-character hexadecimal
    trace ID, without a `projects/PROJECT_ID/traces/` prefix. This supplies
    correlation data; local tests verify the emitted fields, not Cloud Trace
    console linking in a particular deployment. Logs outside a typed boundary
    omit these fields. Route metadata is still unavailable (#331): no raw path
    is promoted into span fields.
    See [Cloud Logging's structured fields](https://docs.cloud.google.com/logging/docs/structured-logging)
    and [trace ID formats](https://docs.cloud.google.com/trace/docs/trace-log-integration).
    This is native deployment logging; Hermit keeps its serial/startup protocol.

**Attack-surface notes (#538).** Two additive APIs were added in `eelcoh/ambit`
(zero new dependencies, `#![forbid(unsafe_code)]`, `attack-surface.md`
unchanged): `Grant::UnixSocket(PathBuf)` in `ambit-lockdown` (single verified
socket inode only) and `Shutdown` / `serve_with_shutdown` /
`DEFAULT_SHUTDOWN_DEADLINE` in `ambit-server-std` (re-exported from
`ambit-server-native`, blocking `accept` woken via loopback connect). In
`punk-server`, `src/shutdown.rs` uses `libc` (already present in server
lockfiles) for `pthread_sigmask` and `sigwait` on Unix targets.

## How the host fits together

```
 Main.punk ─ punk build ─▶ libapp.a            (the app: no I/O of its own)
                                  │  calls roc_alloc, roc_kv_get, roc_clock_now, ...
                                  ▼  is called as roc_handle, once per request
 host/ (Rust, crate punk-server)  App: ambit_server::Handler
                                  │
 server/ (the app's crate) ─────▶ init(...) -> impl Handler; main(): ambit_server_native::serve
```

- `main.roc` and the other `.roc` files: the platform's API, what a punk app
  sees. `hosted { ... }` maps each effect to the C symbol the host exports.
- `host/src/lib.rs`: `App`, the punk app as an ambit `Handler`; the exported
  runtime functions and effects. Each request runs on one thread from start to
  end; the effects find the request's capabilities in a thread-local.
- `ambit-roc-abi` (`eelcoh/ambit` `roc/abi`): Roc's `Str`, `List` and `Try`, and the
  allocator, shared with the cli and tui platforms.

The host reads the app's `[limits]` from `capabilities.json`. `request-body`
can lower ambit's 1 MiB body limit. The host answers 413 before calling the
app. `request-memory` caps the Roc allocations held by one request. A cap
breach, integer overflow, or Roc trap ends that request with 500. The host
logs the error, frees the request's remaining Roc allocations, and rolls
back open transactions. Stack overflow is tracked separately.
[ADR 0009](../../docs/adr/0009-request-isolation.md) ·
[Stack overflow #157](https://github.com/eelcoh/punk/issues/157)

`request-timeout` (default 30 s, must be greater than zero) bounds incoming
request handling across Postgres (`SET LOCAL statement_timeout`, pool wait, and
connect timeout), Mongo (`max_time` and client-side `tokio::time::timeout`),
outbound HTTP (sharing one request budget alongside the per-call cap), and
cooperative Roc allocation checks. A request cut off at its deadline answers
`504 Gateway Timeout`, frees its Roc allocations, and rolls back open
transactions; a handler that finishes past the deadline without hitting a
cutoff delivers its response and logs a warning. A pure non-allocating CPU loop
still holds its worker until it finishes or traps. `memory` is for the
deployment. [ADR 0010](../../docs/adr/0010-incoming-request-timeout.md)

## Not there yet

- **Postgres TLS and Hermit.** Custom CA certificates work through
  `sslrootcert=<file>` (file-backed hosts), runtime `DATABASE_CA`
  (base64-encoded PEM on Linux and containers), or build-time `ca.pem` /
  `DATABASE_CA` embedded into the Hermit image ([ADR 0019](../../docs/adr/0019-hermit-database-ca.md));
  all replace bundled roots. Hermit DNS + TLS verification is covered in
  `test/hermit.sh`, and so are client certificates through the secret
  channel. See [Hermit notes](hermit/README.md).
- **Mongo aggregation.** `Mongo.group` groups on one field. Composite or
  computed group keys and additional stages such as `$unwind` are tracked in
  [#162](https://github.com/eelcoh/punk/issues/162). Index and validator
  declarations work in any module of the program (P304); a validator decoder
  must be defined in the same module as the collection.

- **Key-value storage.** `Kv` exposes get, put, and delete. The Hermit
  example uses an in-memory store. Scans and persistent storage on Hermit
  are tracked in [#162](https://github.com/eelcoh/punk/issues/162).

## Tests in punk: `expect!` and simulations

An app's tests are written in punk, next to its code. `expect! "name"` and
an indented block sends requests to the app (`Sim.request!`) and checks the
answers (`Sim.equal!`, `Sim.check!`); it runs once, on a new app with the
app's `testSettings` and a database of its own. punk gives the platform the
app's `expect!` tests as the list `punk__expects` (`main.roc` requires it next
to `simulations`).

```
expect! "a link can be read back"
    created = Sim.request! (post "https://a.example")
    Sim.equal! 201 created.status
```

The database of a test starts empty. Its first request brings it to the
last version of `schema.sql`; `Sim.migrate! n` first brings it to version
`n` only, and `Sim.sql!` runs SQL on it as the owner of the tables, so a
test can make rows as they were before a migration and see what the app
makes of them after it.

`simulations` are tests in punk that send requests to the app in
a world the test controls: ambit's `sim` capabilities (a clock that moves
only when told, randomness from a seed, a key-value store that can fail),
Postgres and Mongo behind a switch that takes them down, and
`Sim.together!`, which runs requests at the same time and lets the seed pick
which one goes on at each effect (never inside a transaction, which would
hold locks the others wait for). The same seed, the same run.

```
simulations : List Simulation
simulations =
    [ { name = "links made at the same time get their own ids", settings = testSettings, run! = sameTime! } ]

sameTime! : () => {}
sameTime! () =
    answers = Sim.together! [post "https://a.example", post "https://b.example"]
    Sim.equal! [201, 201] (List.map .status answers)
```

The host runs both with the `sim` feature of `punk-server` (only the app
crate's tests turn it on, so a server doesn't carry the simulated world),
in `.punk/host/tests/punk.rs`:

```rust
#[test]
fn punk() {
    punk_server::sim::Simulations::new()
        .tables(|run| {
            testing::simulation_with_capabilities(
                &format!("notes_{run}"),
                notes::SCHEMA,
                notes::CAPABILITIES,
            )
        })
        .run()
        .assert_passed();
}
```

`testing::simulation_with_capabilities` gives each run an empty schema and the
owner of its tables (`punk_server::sim::Tables`), applying
`Owner::grant_from_capabilities` once migrated to the latest version.
Use it for compiled `Db` queries so tests have the same IR cache as the server.
`testing::simulation` and `.database(...)` support raw-SQL tests and test
databases without a query manifest. `.database(...)` gives a database without
an owner, so the test cannot call `Sim.migrate!` or `Sim.sql!`.
`PUNK_ONLY=<part of a name>` runs only the tests and simulations with that in
their name.

Each simulation runs with the seeds 1 to 20 (`PUNK_SIM_SEEDS=n` for more,
`PUNK_SIM_SEED=s` for one), each run on a new app with the simulation's
settings, an empty store and its own database. A failing `Sim.equal!` or
`Sim.check!` is reported with the seed and the run goes on, so one run shows
all that went wrong. An app that defines no `simulations` or `expect!` has
none: punk adds empty lists in the translation. Examples: `examples/shortener/`,
`examples/tutorial/notes/` and `test/server-abi/` (a lost update that
`Sim.together!` finds).

## Outbound HTTP

Outbound HTTP is disabled by default (`NoHttpClient`). To let an app call
external HTTPS/HTTP services, declare exact origins in `punk.toml` (ADR 0005):

```toml
[capabilities.http]
allow = ["https://api.example.com"]
```

The app calls `Platform.HttpClient` (`HttpClient.get!`, `HttpClient.post!`,
`HttpClient.send!`), and the wiring attaches `punk-server-http`:

```rust
let http_client = punk_server_http::Client::from_capabilities_json(CAPABILITIES)?;
Lockdown::new().allow(&http_client) ...
let app = punk_server::App::new(clock, random, kv, settings)?
    .with_http_client(http_client)
    .with_capabilities_json(CAPABILITIES)?;
```

`punk-server-http` enforces the exact-origin allow-list, resolves DNS once and
rejects private/loopback/link-local/metadata IP addresses by default (SSRF and
DNS-rebinding defense), returns `3xx` redirects verbatim without following
them, enforces timeouts and response size caps, and grants only the allowed
ports plus DNS in `Lockdown`. In `expect!` tests and `simulations`, stub
responses with `Sim.httpReply!` and inject outages with `Sim.down! HttpClient`.

#### Authenticate an outbound request

Read the credential with a startup decoder such as
`Config.secret "API_KEY"`. Use the opaque `HttpClient.Header` constructors
when adding fields to an existing request.

```punk
HttpClient.sendWithHeaders!
    [ HttpClient.secretHeader "Authorization" "Bearer " config.apiKey
    , HttpClient.textHeader "Accept" "application/json"
    ]
    request
```

Add the destination to the app's HTTP allow-list and bind the setting to
that exact HTTPS origin.

```toml
[capabilities.http]
allow = ["https://api.example.com"]

[capabilities.http.secret-origins]
API_KEY = ["https://api.example.com"]
```

Generate `.punk/capabilities.json` with `punk check --schema`, then review
the new grant in `punk review`. The client checks the setting and origin
before building the wire request. It rejects duplicate field names that
involve a secret header. A request to a new destination after a redirect
must pass its own origin check.

In a simulation, register a reply with `Sim.httpReply!` and check for the
credential field with `Sim.hasSecretHeader! Get url "Authorization"`.
The assertion uses the last stubbed request for that method and URL and
sees only the field name.

#### Test what the app sends

`Sim.sentTo! method url` gives the requests the app sent to that method and
exact URL since the start of the test, oldest first, each as the
`HttpClient.Request` the app gave.

```punk
expect! "a new note is announced once, with its title"
    Sim.httpReply! Post hook { status = 204, headers = [], body = [] }
    created = Sim.request! (newNote "Milk")
    Sim.equal! 201 created.status
    Sim.equal! [Announce.request "Milk"] (Sim.sentTo! Post hook)


expect! "a refused note is not announced"
    refused = Sim.request! (newNote "")
    Sim.equal! 400 refused.status
    Sim.equal! [] (Sim.sentTo! Post hook)
```

A request counts when the app tried to send it, also without a
`Sim.httpReply!` or during `Sim.down! HttpClient`, so an empty list means
that nothing went out. A secret header comes after the others, with its name
and an empty value: a `Secret` can't become text in a test either.

