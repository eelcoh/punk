# For agents working on this app

This is an HTTP API for notes in Go (standard library `net/http`), with its
notes in Postgres (`pgx`) and users from JSON Web Tokens (HS256).

- `app.go`: the routes, the handlers and the JSON in and out.
- `db.go`: the queries, and the migrations runner.
- `jwt.go`: verifying tokens.
- `main.go`: the HTTP server, settings and database from the environment.
- `migrations/`: SQL files, embedded and applied once each in the order of
  their names when the server starts. Never change one that exists: add a
  new file.
- `app_test.go`: unit tests.

## Rules

- `gofmt` decides the layout; `go vet` is clean.
- SQL only with parameters (`$1`), never built from strings.
- A user writes, changes and removes only their own notes.

## In this benchmark

`./check` runs `go vet`, builds and runs the unit tests. `./test` runs the
HTTP tests of the API as it was, on a fresh Postgres database. Both must pass
when you are done.
