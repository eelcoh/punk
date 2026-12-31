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
2. **Input.** Define a JSON decoder next to the others. Use
   `Need.body (D.parse decoder)` and pass it to `Http.with!` in the route.
   If a route requires authorization, put that need first in `Http.with2!`.
   The handler receives the typed values and leaves request parsing to the needs.
3. **Database.** Write the query as a top-level `Db.Query` value or function
   (a pipeline from the table), and run it in the handler with
   `try Db.run! query`, or `try Db.runAs! user query` when the table's
   policies look at the user. Changes give the number of rows: `0` usually
   means `404`.
4. **Output.** Use `Http.json 200 (E.encode 0 value)`, `Http.problem` for
   problem responses, or `Http.noContent` for a 204.
5. **Errors.** Return database errors from the handler and use
   `Http.recover!` in `handle!` to map them to responses.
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

- Numbers from a request can be anything. Calculate with
  `Int.checkedAdd`, `checkedSub`, `checkedMul` and `checkedDiv`, and answer a
  400 or 422 when they give an `Err`: plain `+` traps on overflow, which is a
  500. `punk check` lists what can still trap, per handler.

## Outbound API credentials

Read the setting with `Config.secret` and pass
`HttpClient.secretHeader "Authorization" "Bearer " config.apiKey` in the
list given to `HttpClient.sendWithHeaders!`. The prefix is public.
Name the exact HTTPS destination in `[capabilities.http] allow` and
`[capabilities.http.secret-origins]` for that setting when requesting
a grant. Stub the reply with `Sim.httpReply!` and verify the field name
with `Sim.hasSecretHeader!`.

Make the request in a pure function, and test in an `expect!` that the
handler sends it, and only then: `Sim.equal! [Mail.request to key]
(Sim.sentTo! Post Mail.url)`, and `Sim.equal! [] (Sim.sentTo! Post Mail.url)`
when it refuses. The list has every attempt to that exact URL, also without
a reply. A secret header has an empty value there.

## Host probe paths

The host handles `/livez` and `/readyz` before the app router, with empty
200/503 bodies. App routes receive no requests until startup (settings,
secrets and migrations) succeeds. Readiness then checks every declared
database, with a shared one-second cache and automatic recovery.

Keep app endpoints off these paths. P507 rejects explicit literal route
patterns and path comparisons in every app module; catch-all and dynamic
routes remain allowed but never see reserved probe paths. When an app
needs one of these paths, change `[server] liveness` or `readiness` in
`punk.toml`, run `punk check --schema`, and rebuild. Use the resulting
readiness path as the startup/readiness probe and the liveness path as the
liveness probe on container orchestrators (including Cloud Run) and Hermit.
The host wiring owns `PORT` (default `8080`); list `"PORT"` in `SETTINGS`
only if app code decodes `Config.int "PORT"`. On Cloud Run, Postgres supports
both TLS and Cloud SQL Unix sockets (`Grant::UnixSocket`), and `SIGTERM` drains
in-flight requests (8 s default deadline); see `platforms/server/README.md`
("On Cloud Run") for details. For current generated native hosts, set the
operator environment `LOG_FORMAT=json` for Cloud Logging stdout JSON lines
with severity, message and time, including startup and Lockdown warnings.
Plain text is the default and has no ANSI on redirected stdout. Keep this
host-only setting out of application `SETTINGS`; invalid values fail startup.
Both formats preserve sanitization/redaction. Existing OTel context adds trace
fields only inside typed spans; never add raw paths or client IDs for correlation.
Older generated hosts need refreshed wiring, not just a dependency update.


## Host telemetry

Telemetry belongs to the host, not endpoint code. In a project with a current
generated host, `[telemetry] otlp = true` is a reviewed deployment-egress change;
run `punk check --schema` and use `punk run`/`build`/`test`. Do not hand-edit
Cargo features or add spans in `.punk`. Older hosts need the current generated
wiring, not just a dependency update.

The operator configures `OTEL_EXPORTER_OTLP_ENDPOINT`; unset/empty starts no
exporter. Keep all host telemetry keys out of app `SETTINGS`; authentication
headers are deployment secrets (on Hermit, the startup secret channel, never
boot args). Public collectors need HTTPS; private collectors need the explicit
host private-endpoint flag. This grants no app HTTP capability.

Request spans and logs already share IDs. Log fixed messages or reviewed,
non-sensitive domain facts; never raw request paths, query/body values, cookies
or credentials. Probes produce no spans/RED samples, and route metrics remain
`UNMATCHED` until host-visible route metadata exists. Postgres query child spans
include the operation and `punk.query.id`, also inside transactions, but never
SQL or parameter values. Mongo operations produce child spans with a fixed
operation label, never collection names, filters, documents or values. Outbound
HTTP calls also get child spans and a fresh host-owned `traceparent`, without
URL paths, queries, payloads, headers or credentials in OTLP. Do not copy incoming
context headers into outbound requests: plain context headers are removed and
secret context headers are refused even with export disabled.
Hosted `Secret.verifyHmacSha256!` calls already
count accepted/rejected outcomes without secret spans or identifying labels.
Pure `Secret.matches`, signing and secret reads are not counted. Do not build
telemetry into endpoints.

Pool checkout durations are also host-owned. Postgres measures connection
acquisition; Mongo uses the driver's completed checkout events. Both exclude
query execution and label only the backend. Startup/readiness checkouts can
contribute without request spans or RED samples. Do not add pool timers to
application code or log connection strings to explain a slow checkout.

For host performance work, use `bench/telemetry-noop/run.py` to compare a
generated handler with the feature off and opted in with no endpoint. Preserve
the raw paired samples and report the workloads and limits. The active local
sink mode is informative; keep received/drop counts with its results. Individual
median/p99 use a separate timing pass, not batch-average percentiles; see
`platforms/server/host/telemetry-performance.md`. CI `--smoke` checks
functionality only; its shared-runner timings are not performance evidence.
