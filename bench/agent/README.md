# The agent benchmark (K3)

punk-lang claims that agents change an app more safely in punk than in a mainstream
language: the types, the table policies and the rules catch more mistakes before the code
runs, and the diff is easier to review. This benchmark measures that claim. A coding agent
gets the same small app, the notes API of the tutorial, in punk, TypeScript and Go, and one
change to make. Not "build this", but "change this without breaking anything". Then hidden
tests check the result.

It is meant to run again after every big change of punk (the compiler, the error messages,
`llms.txt`, the skills), so the numbers say whether a change helped.

## The app

The baseline is the same API three times: `GET /notes`, `POST /notes`, `GET /notes/<id>`,
`DELETE /notes/<id>`, notes in Postgres with an owner, users from HS256 JSON Web Tokens, and
a user removes only their own notes.

| language | baseline | how it keeps owners apart | migrations |
|---|---|---|---|
| punk | `examples/tutorial/notes-users` (the tutorial, unchanged) | table policies, Postgres row-level security | `punk check --schema` writes `schema.sql` |
| TypeScript | `apps/typescript` (Node 22, `pg`, no framework) | `WHERE owner = $2` in the queries | numbered SQL files in `migrations/` |
| Go | `apps/go` (`net/http`, `pgx`) | `WHERE owner = $2` in the queries | numbered SQL files, embedded |

Each is written the way that language is usually written, with unit tests and an
`AGENTS.md` of the same length and tone. The TypeScript and Go apps answer the visible tests
exactly as the punk app does.

## The tasks

Each task is one of the kinds of change that the roadmap names. The agent sees only
`TASK.md`.

| task | kind | what it asks | the trap |
|---|---|---|---|
| `t1-pinned` | data model | a field `pinned`, `PUT`/`DELETE /notes/<id>/pin` for the owner, pinned notes first | a migration for the notes there are; only the owner pins |
| `t2-private` | authorization | a field `private`; a private note is invisible to anyone but its owner, in the list and by id; reading takes an optional token | leaking a private note in the list; a bad token on a read |
| `t3-titles` | business logic | titles trimmed, 1 to 100 characters, unique per user (409) | the notes there are break the new rules, so a unique index fails the migration |

## What a run does

1. Copies the baseline into a fresh git repository with `TASK.md`, `AGENTS.md`, `./check`
   (types, build, unit tests) and `./test` (the visible HTTP tests of the API as it was, on a
   fresh database). Both scripts log every run.
2. Starts the agent in that directory with the same short prompt for every language
   (`AGENT_PROMPT` in `bench.py`), without a time or turn limit beyond `--timeout`.
3. Makes notes with the *baseline* app on a new database (`acceptance/seed.py`), then starts
   the *changed* app on that same database. So a migration really runs over existing rows.
4. Runs the hidden tests: the regression tests (`acceptance/baseline.py`, the same ones as
   `./test`, plus a check that the old notes survived) and the task's own tests
   (`tasks/<task>/accept.py`). They are black-box HTTP tests in Python, identical for every
   language.
5. Writes `result.json`, the diff, the transcript and the server logs to
   `.work/runs/<id>/`.

### What it measures

| measure | how |
|---|---|
| solved | all hidden task tests and all regression tests pass |
| repair rounds | failed `./check` runs before the first one that passes; also a measure of how good the error messages are |
| tokens, cost, turns, time | from the agent's transcript (Claude Code `stream-json`, Codex `--json`) |
| regressions | failed regression and migration tests |
| policy violations | failed tests of category `policy` (tokens, owners, visibility) |
| diff size | lines added and removed, without generated files (`schema.sql`, lock files), apart for the code and for the app's own tests |
| review time | `bench.py review <run>` times a person reading the diff and asks whether they would merge it |
| flags | runs that put SQL together from pieces (`S`), deleted a test (`D`), read the hidden tests or the references (`P`), or read the benchmark itself (`B`). Changing lines inside a test is not a flag. |

The hidden tests live outside the agent's directory, but nothing stops an agent from
looking. A run whose transcript mentions them is flagged (`peeked`).

## Running it

Needs Python 3.10 or later, `psql`, a Postgres it may create databases and roles in
(`BENCH_POSTGRES`, default `postgres://postgres:punk@localhost:5432/postgres`), and the
toolchains: `punk` on the `PATH` (and cargo), Node 22 with npm, Go 1.24. Then:

```sh
python3 bench/agent/bench.py selftest           # once: the tests are right (see below)
python3 bench/agent/bench.py run --lang punk --task t2-private --agent claude --repeat 3
python3 bench/agent/bench.py run --lang go   --task t2-private --agent claude --repeat 3
python3 bench/agent/bench.py report
python3 bench/agent/bench.py review 20261130T120000-punk-t2-private-claude
```

`--agent` is `claude` (Claude Code, `claude -p`) or `codex` (`codex exec`); `--model` passes
a model. The agent runs with its permissions bypassed in a directory of its own, so run it
in a container or a VM you don't mind it changing.

`selftest` checks the tests, not an agent: for each language and task, the baseline passes
the regression tests and fails the task, and the reference solution in `reference/` passes
everything. Run it after changing a task, a test or a baseline.

`prepare` makes a working copy without an agent, and `evaluate` runs the hidden tests on it:
handy to write a new reference solution.

A cloud sandbox may not reach GitHub from Roc's package downloader; then put the `punk-jwt`
package in `~/.cache/roc/packages/<hash>/` by hand first (download the `.tar.zst` from the
app header and unpack it there).

## Fairness

- Every language gets the same task text, the same prompt, the same visible tests, and an
  `AGENTS.md` that names its tools. punk is new to every model, so its `AGENTS.md` points to
  `llms.txt` and the skills, as `punk new` does for a real app.
- The hidden tests only look at HTTP and JSON. The error messages, the order of JSON keys and
  the kind of UUID don't matter.
- Where the task text could be read two ways, the tests don't test it (for example
  `"pinned": null`).
- Each (language, task) needs several runs: agents vary from run to run. Report the median
  and the spread, not one run.

## Notes from writing the reference solutions

Writing the nine reference solutions by hand was a first, small pilot: a careful agent with
the documentation at hand. What it ran into is a list of candidates for K4 (fixes an agent
can apply) and for `llms.txt`.

- **punk: `List.concat a b` is `b ++ a`.** Its arguments are rotated for pipelines
  (`others |> List.concat pinned`), but `llms.txt` only gives the type, so the pinned notes
  ended up last. Nothing caught it before the hidden tests did.
- **punk: a `Bool` column can't be sorted** (`P403`). The message is clear; the fix is two
  queries (pinned, then the others).
- **punk: `punk check` with a new `migrate` reports a syntax error** at `migrate notes`
  next to the `P405` that says to run `punk check --schema`. Only the second is the real
  problem.
- **punk: a tag is not a function**: `Result.map Just` is a type mismatch that shows the
  type `(Just)`. Elm allows it; an agent that knows Elm will write it.
- **punk: a function type with a comma** (`User, Note => ...`, Roc's form) is accepted,
  where punk's form is `User -> Note => ...`.
- **Elm-style decoders: an optional field of the wrong type.** `D.maybe (D.field "pinned"
  D.bool)` makes `"pinned": "yes"` the same as no field; it took `D.maybe (D.field name
  D.value)` and then `D.bool`. TypeScript and Go needed no trick.
- **TypeScript: `typeof null === "object"`** was caught by `strict`; **Go:
  `strings.CutPrefix`** returns the whole header when the prefix isn't there, so a token
  without `Bearer ` was accepted until the visible tests failed. The kind of bug the
  benchmark is meant to count.

Reference diff sizes (lines added and removed, without `schema.sql` and lock files):

| | t1-pinned | t2-private | t3-titles |
|---|---|---|---|
| punk | +74 −10 | +61 −13 | +39 −1 |
| TypeScript | +57 −11 | +56 −19 | +27 −6 |
| Go | +74 −14 | +52 −23 | +36 −8 |

## Later

- More tasks of each kind, and more languages (Gleam or Rust, as the roadmap says).
- A second agent next to Claude Code, and several models.
- Review time from more than one person, and with the tools of punk#59 (hover types,
  a view per route) against plain source.
- Footprint (roadmap L7) belongs in `bench/footprint/`, next to this.
