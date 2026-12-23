# For agents working on this app

This is an HTTP server in [punk-lang](https://github.com/eelcoh/punk) on the
`server` platform (`platform "server"`). Its entry point is
`main = { settings = settings, handle! = handle! }`: a `Config.Decoder` for
the app's `Settings`, and `handle! : Settings -> Request => Response`. Read
the language reference first:
`~/.punk/current/share/punk/llms.txt` (or `src/punk/llms.txt` in the punk
repository).
See **Style** in that reference for module boundaries and server layout.

## Rules

- punk is Elm-like: `f a b`, `fn x =`, `case ... of`, `|>`, `Maybe`,
  `Result`. When in doubt, do what Elm does. There are no loops: use
  `List.*`, `fold`, or recursion.
- Every top-level function has a type annotation.
- No `crash` or `dbg` outside `expect` tests. Return `Result` with your own
  error tags.
- `punk fmt` decides the layout. Every `.punk` file is formatted.
- Before you say a change is done, the loop below is clean and the tests pass.
- `punk.toml` says what the app may do (the clock, randomness, the log,
  files, which tables with which operations). It is the person's: never
  widen it on your own. When a feature needs more (error P501), name the
  line it needs in your answer or PR, as a change for review.
- Settings come from the `settings` decoder, never from a constant in the
  code. A password, key or token is a `Secret` (`Config.secret "API_KEY"`),
  never a `Str`, and compared with `Secret.matches`. A new setting also
  needs its name in `SETTINGS` in `.punk/host/src/lib.rs`: say so in the PR,
  because that list is what the server lets the app read.

## Work loop

```
punk fmt src/Main.punk
punk check --json src/Main.punk # fix the first problem, repeat
punk test src/Main.punk         # the expect tests next to the code
punk test                       # API tests and simulations
punk run                        # run it from the project directory
punk build                      # write the executable to build/
```

Tests are written in punk, in the app, never in Rust:

- `expect` for pure functions (a route, a decoder, a rule).
- `expect! "what it shows"` for the API: `Sim.request!` sends a request to
  the app, and `Sim.equal! expected actual` or `Sim.check! "why" condition`
  checks the answer. Settings come from `testSettings`. Make a token with
  `Sim.signedToken! key claims`.
- `simulations` for time, outages and requests at the same time
  (`Sim.together!`, `Sim.advance!`, `Sim.down!`): they run with 20 seeds,
  and a failure names its seed (`PUNK_SIM_SEED=<seed>` runs it again).

`PUNK_ONLY=<part of a name> punk test` runs only those tests. See
llms.txt for every `Sim` function. `.punk/host/tests/punk.rs` runs them:
don't add tests there.

Skills: `punk-check-loop` and `punk-endpoint` (a new route).

## With Postgres

Projects created with `--db postgres` use `PUNK_TEST_POSTGRES` to give each
API test or simulation a database schema of its own. The tables in the app
define the schema. Run `punk check --schema src/Main.punk` after changing a
query or table. It updates `.punk/capabilities.json` and `src/schema.sql`.
Use the `punk-migration` skill for table changes. Every table declares
all four policies. Mention policy changes in the PR. Use the query language
or parameterized `Sql.query` for SQL.

To test a migration, start at the old version with `Sim.migrate!`, load
rows as they were with `Sim.sql!`, then migrate and check the API response.

## What the app can do

Only what the `server` platform gives and the app imports: `Http`, `Db`
or `Postgres`, `Mongo`, `Kv`, `Clock`, `Random`, `Config`, `Secret`, `Log`. The
Rust crate in `.punk/host/` decides which of them the app really gets.
