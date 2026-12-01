# A migration

Notes should come newest first, so each note needs the time it was made.
That is a new column, and the notes already in the database need a value
for it: a migration.

In punk you don't write the SQL of a migration. You change the table in the
program, say how an old row becomes a new one, and `punk check --schema`
writes the next version of `schema.sql`. The server applies it when it
starts.

The app after this page and the next is
[`examples/tutorial/notes/Notes.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/Notes.punk).

## Change the table

Add `created` to the row: a `Posix`, a moment in time, as in Elm's `Time`.
Postgres stores it as `timestamptz`:

```elm
{{#include ../../../examples/tutorial/notes/Notes.punk:table}}
```

`punk check Notes.punk` now finds every place that has to change with it.
First it doesn't know `Posix`; import it with the rest of `Time`:

```elm
import Platform.Time exposing [Posix]
```

The note made in `create!` misses `created`, so give it the time, from the
clock:

```elm
            note =
                { id = Uuid.generate! ()
                , title = new.title
                , body = new.body
                , created = Time.now! ()
                }
```

Put it in the JSON, as ISO 8601 text in UTC (`"2026-11-24T12:14:20.123Z"`),
which is what clients of a JSON API expect:

```elm
encodeNote : Note -> Value
encodeNote note =
    E.object
        [ ("id", E.string (Uuid.toString note.id))
        , ("title", E.string note.title)
        , ("body", E.string note.body)
        , ("created", E.string (Time.toIso8601 note.created))
        ]
```

and sort on it, newest first:

```elm
allNotes : Db.Query (List Note)
allNotes =
    notes
        |> Db.sortByDescending (fn note = note.created)
        |> Db.all
```

## The migration

`punk check` is left with one problem, `P405`: the table differs from
`schema.sql`. A new column that isn't a `Maybe` needs a value for the rows
that are there, so say how an old note becomes a new one. Add a `migrate`
to `Notes.punk`, right after the `table notes` block (after its `delete`
line), at the start of the line like `table` itself:

```elm
table notes : Note
    key id
    read everyone
    insert everyone
    update everyone
    delete everyone

migrate notes
    fn old = { old | created = Time.millisToPosix 0 }
```

The old notes get `Time.millisToPosix 0`: 1970, older than any note. A migration runs in
the database, like a query, so it can use the old row and constants, but
not the clock. Now write version 2:

```sh
punk check --schema Notes.punk
# ./schema.sql: version 2:
#   notes: created added, to_timestamp(0::double precision / 1000) for the rows there are
```

Read what it added to `schema.sql`:

```sql
-- punk version 2
-- table notes : id Uuid key, title Str, body Str, created Posix
...
ALTER TABLE notes ADD COLUMN created timestamptz;
UPDATE notes SET created = to_timestamp(0::double precision / 1000);
ALTER TABLE notes ALTER COLUMN created SET NOT NULL;
...
```

The `migrate` has done its job, so remove its two lines again. A `migrate` that is
already in `schema.sql` is itself a `P405`, so `punk check` reminds you.

```sh
punk check Notes.punk     # no problems
```

Never change a version that is in `schema.sql` already. The server keeps a
checksum of each version it applied, and refuses to start when one changed.

## Migrate the database

Start the server again:

```sh
cd server
cargo run
# ... applied version 2 of schema.sql
```

The server saw that the database had version 1, and applied version 2 in
one transaction. Two servers starting at once apply it only once.

```sh
curl -s localhost:8080/notes -d '{"title": "Call Sam", "body": "about Friday"}'
curl -s localhost:8080/notes
# [{"id":"019ab5d0-...","title":"Call Sam","body":"about Friday","created":"2026-11-24T12:20:00.000Z"},
#  {"id":"019ab5c4-...","title":"Shopping","body":"milk, bread","created":"1970-01-01T00:00:00.000Z"}]
```

The note from before the migration is still there, made in 1970, at the
end.

## Test it

First the tests next to the code. The encoder now has `created`, so its
`expect` does too:

```sh
punk test Notes.punk
```

Then the tests of the whole app, which send requests to it. They are in
punk too, in `Notes.punk`: an `expect!` (with `!`, as a function with
effects) has a name, and below it what it does:

```elm
{{#include ../../../examples/tutorial/notes/Notes.punk:test-settings}}

{{#include ../../../examples/tutorial/notes/Notes.punk:expect-read-back}}
```

- `Sim.request! req` gives the request to the app, as one from the network,
  and gives its response.
- `Sim.equal! expected actual` checks a value, and `Sim.check! "what should
  hold" condition` a condition. A failure is reported, and the test goes on,
  so one run shows everything that went wrong.
- `testSettings` are the settings the app gets in the tests (the next page
  is about settings; until then the list is empty).

Each `expect!` runs on a database of its own, a fresh schema of
`PUNK_TEST_POSTGRES`, at a clock that starts at 2023-11-14 22:13:20 UTC and
only moves when the test says so (`Sim.advance! 60000`, a minute). That is
why the test knows the `created` of the note.

A migration gets a test too: the notes from before it should look right
after it. `Sim.migrate! 1` starts the test's database at version 1 of
`schema.sql`, `Sim.sql!` adds a row as it was then (as the owner of the
table, past its policies), and the first request brings the database to the
last version, as the server does when it starts:

```elm
{{#include ../../../examples/tutorial/notes/Notes.punk:expect-migration}}
```

The tutorial's
[`Notes.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/Notes.punk)
has a test for each route. `cargo test` in `server/` runs them
(`server/tests/punk.rs` only does the wiring); `PUNK_ONLY=migration cargo
test` runs only the tests with `migration` in their name. A failure says
which test, and what it saw:

```
expect! "the migration keeps the old notes" failed:
  - expected "{\"id\":...,\"created\":\"1970-01-01T00:00:00.000Z\"}", got "{\"error\":\"no note ...\"}"
```

```sh
cargo test
git add -A
git commit -m "Notes: newest first"
```

Next: [settings and a secret](settings.md).
