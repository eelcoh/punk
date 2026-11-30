# For agents working on this app

This is an HTTP API for notes in TypeScript on Node 22, with its notes in
Postgres (the `pg` package) and users from JSON Web Tokens (HS256).

- `src/app.ts`: the routes, the handlers and the JSON in and out.
- `src/db.ts`: the queries, and the migrations runner.
- `src/jwt.ts`: verifying tokens.
- `src/main.ts`: the HTTP server, settings and database from the environment.
- `migrations/`: SQL files, applied once each in the order of their names
  when the server starts. Never change one that exists: add a new file.
- `src/app.test.ts`: unit tests (`node:test`).

## Rules

- `strict` TypeScript; no `any`, no `@ts-ignore`.
- SQL only with parameters (`$1`), never built from strings.
- A user writes, changes and removes only their own notes.

## In this benchmark

`./check` type-checks and compiles (`tsc`) and runs the unit tests. `./test`
runs the HTTP tests of the API as it was, on a fresh Postgres database. Both
must pass when you are done.
