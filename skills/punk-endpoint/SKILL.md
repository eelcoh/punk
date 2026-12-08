---
name: punk-endpoint
description: Use when adding or changing an HTTP endpoint in a punk server app (platform "server"). Covers the route, decoding the JSON body, the query, the response, and its simulation.
---

# Add an endpoint to a punk server app

A server app has one entry point, `handle! : Settings -> Request => Response`
(the app's settings, typed by its `Config` decoder, and the request), which
usually calls a `route! : Request => Result Response _` that does a `case`
on `toRoute req`: the app's own `type Route`, one tag per endpoint, read
from `(Http.method req, Http.segments req)`. Models to copy from are
`examples/todos/src/Main.punk` (a JSON API) and `examples/notes/src/Main.punk`
(users, policies, transactions).

## Steps

1. **Route.** Add a tag to `type Route` (`MarkDone Str`), a branch to
   `toRoute` before the catch-all `_ ->`:
   `(Post, ["todos", id, "done"]) -> Just (MarkDone id)`, and a branch to
   `route!`: `Just (MarkDone id) -> markDone! id` (the compiler says so if
   you forget it). A path part bound to a name (`id`) is a parameter. Add an
   `expect` next to `toRoute`:
   `expect toRoute (Http.request Post "/todos/t1/done") == Just (MarkDone "t1")`,
   and run `punk test App.punk`.
2. **Input.** For a JSON body, write a decoder next to the others, in Elm
   style (`D.field "title" D.string`, `D.map2 ...`). Decode with
   `D.decodeString decoder text`, and answer `400` with the decoder's error
   (`D.errorToString`) when it fails. Never trust a field you didn't decode.
3. **Database.** Write the query as a top-level `Db.Query` value or function
   (a pipeline from the table), and run it in the handler with
   `try Db.run! query`, or `try Db.runAs! user query` when the table's
   policies look at the user. Changes give the number of rows: `0` usually
   means `404`.
4. **Output.** Build the JSON with an encoder (`E.object [...]`) and a
   response record:
   `{ status = 200, headers = [("content-type", "application/json")], body = Str.toUtf8 (E.encode 0 value) }`.
   Use the app's existing helpers when it has them.
5. **Errors.** Database errors go up as the `Err` of `route!`, and `handle!`
   turns them into a 5xx. Don't catch them in the handler.
6. **Check.** Run the skill `punk-check-loop` until it is clean.
7. **Test.** Add an `expect!` test to the app, in punk, next to the others:
   `expect! "what it shows"`, then on the lines below `Sim.request!` to send
   the request and `Sim.equal! expected actual` for the status and the body.
   Use the app's test helpers (`testSettings`, a request with a token, the
   body as text) when it has them. Add a simulation (`simulations`) only for
   requests that meet (`Sim.together!`), time (`Sim.advance!`) or an outage
   (`Sim.down! Database`). Run `punk test` from the project directory: it runs
   the `expect!` tests once and the simulations with 20 seeds.
   `PUNK_ONLY=<part of a name>` runs only those; a failing simulation names
   its seed (`PUNK_SIM_SEED=<seed>`). Database tests need
   `PUNK_TEST_POSTGRES` (or `PUNK_TEST_MONGO`). Don't write tests in Rust.
8. Update the list of endpoints in the app's doc comment and in the host's
   `src/lib.rs` under `.punk/host/` (or `server/` in older projects).

## Rules

- Keep routing, validation, query construction and response encoding pure.
  Run capabilities in `handle!` or focused `!` helpers. See **Style** in
  `llms.txt` for module boundaries, readable pipelines and server layout.
- The platform's modules an app imports are all it can do. Don't import one
  you don't need.
- Keep SQL out of strings. Use the query language, and `Sql.query` with
  parameters only for what it can't do (see `llms.txt`).
