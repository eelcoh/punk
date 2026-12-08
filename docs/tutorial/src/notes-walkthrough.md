# Follow a request through the notes app

A maintainer reviewing a change to note creation can start with one request.
With the configured API key in `Authorization: Bearer <key>`, `POST /notes` accepts
`{"title":"Shopping","body":"milk, bread"}`. The app validates it, inserts one
row, and returns that row as JSON with status 201.

```text
Client → Rust HTTP host → Punk route and decoder
                            │
                            │ Db.run! (Db.insert note notes)
                            ▼
                         Rust Postgres adapter → Postgres
```

| File | What to look for |
|---|---|
| [src/Main.punk](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/src/Main.punk) | Routes, settings, request decoding, table policy, queries, and response encoding |
| [punk.toml](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/punk.toml) | Entry point, dependencies, and allowed capabilities |
| [src/schema.sql](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/src/schema.sql) | Recorded Postgres schema changes |
| [Rust startup](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/.punk/host/src/main.rs) | How the host starts and connects to Postgres |
| [Postgres test runner](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/.punk/host/tests/punk.rs) | How `expect!` requests reach the app against an isolated Postgres schema |

## Route and validate

The Rust host passes the request to `handle!`. The router selects
`CreateNote` for `POST /notes` and checks the API key before calling `create!`.
The decoder requires a string for each of the two input fields.

```punk
{{#include ../../../examples/tutorial/notes/src/Main.punk:routes}}
```

```punk
{{#include ../../../examples/tutorial/notes/src/Main.punk:json}}
```

## Insert and respond

`create!` returns a 400 response from the decoder's error branch. The ID,
clock, and database effects appear only in the success branch. The app builds
an insert value using `Db.insert`, and the host executes it when the app
calls `Db.run!`. Postgres applies the table policy. The handler encodes the
note only after the insert succeeds.

```punk
{{#include ../../../examples/tutorial/notes/src/Main.punk:create-note}}
```

| Field | Request JSON | Punk | Postgres | Response JSON |
|---|---|---|---|---|
| Title | `"title":"Shopping"` | `Str` | `title text` | `"title":"Shopping"` |
| Body | `"body":"milk, bread"` | `Str` | `body text` | `"body":"milk, bread"` |
| ID | | `Uuid` from `Uuid.generate!` | `id uuid` | `"id":"<uuid>"` |
| Creation time | | `Posix` from `Time.now!` | `created timestamptz` | `"created":"2023-11-14T22:13:20.000Z"` in the test |

## Verify both paths

The read-back spec checks the 201 status, the exact JSON with the generated
UUID, the simulated timestamp, and a 200 response when it reads the row back.

```punk
{{#include ../../../examples/tutorial/notes/src/Main.punk:expect-read-back}}
```

The bad-body spec sends only `title`. It checks for 400 and a JSON error
object. The decoder explains which field is missing.

```punk
{{#include ../../../examples/tutorial/notes/src/Main.punk:expect-bad-body}}
```

## Edit the request body

Try deleting the `body` field or changing its type. The browser example uses the JSON value parser and checks the same required
fields as the server. It returns the validated input. The specs above cover
the server decoder and database behavior.

<div hidden data-punk-editor="example" data-source="NotesValidation.punk">
  <button type="button">Edit request example</button>
  <span role="status"></span>
</div>
<script type="module" src="browser/editor.mjs"></script>

Run the test from the example's `.punk/host/` directory with a Postgres test
connection in `PUNK_TEST_POSTGRES` and `PUNK_REQUIRE_POSTGRES=1` to require it. The command is
`cargo test --locked --test punk`.
Set `PUNK_ONLY` to a test name to run a single case.

## Check your understanding

- Where does a request with a missing `body` leave the handler?
- At which line does the insert cross from Punk into the host?
- If notes acquire a new stored field, which files describe and record that
  change, and which code controls whether the field appears in the response?

For another application walkthrough, pick one request, map the host and app
files, trace validation and effects through the actual source, then show a
success and a failure from the specs. Use the book's include-anchor check to
keep excerpts attached to the source, and keep status and body assertions in
the integration specs.
