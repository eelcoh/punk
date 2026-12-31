# A JSON API for notes

Now the real app: notes, stored in Postgres, with JSON in and out.

| Request | Response |
|---|---|
| `GET /notes` | `200`, all notes as a JSON array, by title |
| `POST /notes` with `{"title": "Shopping", "body": "milk, bread"}` | `201`, the new note |
| `GET /notes/<id>` | `200` with the note, or `404` |
| `DELETE /notes/<id>` | `204`, or `404` |

A note looks like
`{"id": "019ab5c4-1e2f-7a3b-9c4d-5e6f7a8b9c0d", "title": "Shopping", "body": "milk, bread"}`,
and every error is `{"error": "what went wrong"}`.

Replace everything in `src/Main.punk` with the parts below, in order. The whole
file is
[`examples/tutorial/notes-v1/src/Main.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes-v1/src/Main.punk),
if you'd like to copy it at once. Keep `module Main` as the module header
when copying it into `src/Main.punk`.

## The header

```punk
module Main exposing (Settings, main)

import Platform.Http as Http exposing [Request, Response]
import Platform.Config as Config
import Platform.Db as Db
import Platform.Uuid as Uuid
import Platform.Log as Log
import Json.Decode as D
import Json.Encode as E
import Json.Value
```

The app is a module like any other. Which platform it runs on, and which
packages it uses, is in `punk.toml` at the project root:

```toml
[app]
platform = "server"
```

The app is `src/Main.punk` by default, and `json` comes with punk, so
neither needs a line.

Each `import` of `Platform` is a capability: the database, UUIDs (new ids
need randomness and the clock), the log. They are the only effects the app can do. It cannot
open files or make other connections, because the platform gives it no way
to.

After the comment that says what the app does comes `main`, as in the hello
world: no settings yet.

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:main}}
```

## The table

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:table}}
```

A `table` says what a row is (a record type) and which field is the key.
The key is a `Uuid`: an id no other note has, made by the app without
asking the database (`Uuid.generate!`), and stored as Postgres's `uuid`. A
column is a `Str`, `Int`, `Float`, `Bool`, `Uuid`, `Posix` (a time, on the
next page) or a `Maybe` of one.
The four lines after it are the table's security policy, and all four are
required: who may read, insert, update and delete rows. This API has no
users yet, so `everyone` may do everything. With users, a policy is a
function of the user and the row, such as `read fn user note = note.owner
== user.id`, and Postgres itself enforces it as row-level security.

Run `punk check` now:

```sh
punk check src/Main.punk
```

It stops you with `P405`: the tables in the program differ from
`schema.sql`. The program is the truth, and `schema.sql` is its history,
which punk writes:

```sh
punk check --schema src/Main.punk
```

`schema.sql` now has version 1: the table, with row-level security and its
policies.

```sql
-- punk version 1
-- table notes : id Uuid key, title Str, body Str
...
CREATE TABLE notes (
    id uuid PRIMARY KEY,
    title text NOT NULL,
    body text NOT NULL
);
ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
...
```

Commit it with the program. The server applies each version once, when it
starts.

## Queries

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:queries}}
```

A query is a pipeline that starts at a table, like a list pipeline in Elm:
`Db.filter`, `Db.sortBy`, `Db.map`, and at the end `Db.all` (a list),
`Db.first` (a `Maybe`), `Db.update` or `Db.delete` (the number of rows
changed). The compiler turns each pipeline into one SQL statement with
parameters, so `findNote` becomes
`SELECT id, title, body FROM notes WHERE id = $1 LIMIT 1`. There is no SQL in
strings to get wrong, and a field that isn't in the table, or a type that
doesn't match, is a compile error.

A query is a value of type `Db.Query a`. Nothing happens until it runs, with
`Db.run!`.

## JSON

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:json}}
```

JSON in and out is written by hand, as in Elm. A decoder says which fields it
needs and what type they have: `newNote` needs a string `title` and a string
`body`, and fails with a clear message when the body of the request has
something else. An encoder builds the JSON from a value. Nothing is derived
from the type, so the JSON of the API is right there in the code, and
changing the type cannot change it by accident.

## Routes

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:route-type}}
```

A `Route` is what a client can ask for, one tag per row of the table above.
`ShowNote Uuid` carries the id from the path. `toRoute` reads it from the
method and the parts of the path: a list pattern like `["notes", id]`
matches a path of exactly two parts, the first `notes`, and names the
second `id`. That `id` is text; `Uuid.fromString id` is `Just` the UUID, or
`Nothing` when the text isn't one, so `Maybe.map ShowNote` makes a path
like `/notes/n12` a 404 before any query runs. A method or path the API
doesn't know is `Nothing` too.

The `expect`s are tests, next to the code they test. Run them:

```sh
punk test src/Main.punk
```

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:routes}}
```

`route!` does a `case` on the route, and gives a `Result`: the response, or
an error from the database. Because `case` must cover every tag, adding a
route to `Route` without handling it here is a compile error.
`handle!` turns the errors into responses, so a client never sees a crash.
The `_` in `Result Response _` lets the compiler work out the error type:
here what the database can return, `PgErr` and `RowErr`. Forgetting one of
them is a compile error too.

## Handlers

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:handlers}}
```

`try` runs an effect that returns a `Result`, and returns early with the
error when it fails, like `?` in Rust. So `try Db.run! allNotes` is the list
of notes, or `route!` stops there with the database's error.

Two questions tell you which type to expect, here and in your own functions:

- Can the answer be "there is none"? Then it is a `Maybe`, as with
  `Uuid.fromString`, `List.head` and `Dict.get`.
- Did something go wrong that you may want to report? Then it is a `Result`,
  as with `Db.run!`.

A function can need both. `Kv.get! : Str => Result (Maybe Str) [KvErr Str]`
reads a key from the key-value store: the store can fail, and a store that
works may not have the key. In the same way `Db.first` gives a `Maybe` row
inside the `Result` of `Db.run!`. `try` is for the `Result`; the `Maybe` you
take apart with `case` or `Maybe.withDefault`.

## Helpers

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:helpers}}
```

## Tests next to the code

```punk
{{#include ../../../examples/tutorial/notes-v1/src/Main.punk:tests}}
```

An `expect` at the top level of the file is a test, next to the code it
tests, as in Roc. `punk test` runs them:

```sh
punk test src/Main.punk
```

They test what is pure: decoders, encoders, helpers. What does effects, a
request through `handle!` to the database, is tested by `expect!`: also in
punk, next to the code, on a real Postgres (see [the next
page](migration.md#test-it)).

## Run it

```sh
punk check src/Main.punk     # no problems
punk run
```

The server makes the table (version 1 of `schema.sql`) as you, and then
connects as `notes_app`. In another terminal:

```sh
curl -s localhost:8080/notes -d '{"title": "Shopping", "body": "milk, bread"}'
# {"id":"019ab5c4-1e2f-7a3b-...","title":"Shopping","body":"milk, bread"}
curl -s localhost:8080/notes
# [{"id":"019ab5c4-1e2f-7a3b-...","title":"Shopping","body":"milk, bread"}]
curl -s localhost:8080/notes -d '{"title": "no body"}'
# {"error":"the value: Expecting an OBJECT with a field named `body`, but got {\"title\":\"no body\"}"}
```

`psql notes` shows the same row: `SELECT * FROM notes;`.

Commit:

```sh
git add -A
git commit -m "Notes: a JSON API on Postgres"
```

Next: [a migration](migration.md).
