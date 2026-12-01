# Simulations

The tests of [the JSON API](notes-api.md) so far are of two kinds: `expect`s
next to the code, for the parts without effects, and the Rust tests in
`server/tests/`, which send requests to the app on a real database. This
page adds a third kind, written in punk itself: **simulations**. A
simulation sends requests to the app in a world the test controls:

- the clock only moves when the simulation moves it,
- randomness (`Uuid.generate!`, `Random.u64!`) comes from a seed,
- the database can go down, and come back,
- requests can run at the same time, in an order the seed picks.

Each simulation runs with 20 seeds. A failure names its seed, and running
that seed again gives exactly the same run: no flaky tests.

This works because a punk app reaches the world only through its platform.
The server that runs it hands it the real clock and the real database; the
simulation hands it simulated ones (ambit's `sim` capabilities), and the app
can't tell the difference.

The app after this page is
[`examples/tutorial/notes/Notes.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes/Notes.punk),
the notes API of the pages before [Users with tokens](users.md).

## The simulations

Add them at the end of `Notes.punk`:

```elm
import Platform.Sim exposing [Simulation]
```

```elm
{{#include ../../../examples/tutorial/notes/Notes.punk:simulations}}
```

`simulations` is a list: each has a name, the settings the app gets (the
`API_KEY` it reads with its `settings` decoder) and a function with effects
that does the work:

- `Sim.request! req` gives the request to the app, as one from the network,
  and gives its response.
- `Sim.equal! expected actual` checks a value. A failure is reported, and the
  simulation goes on, so one run shows everything that went wrong.
  `Sim.check! "what should hold" condition` checks a condition.
- `Sim.down! Database` takes the database down: from then on every query
  fails as Postgres does when its connection is gone (SQLSTATE `08006`), and
  the app answers what it answers then (here a `503`). `Sim.up! Database`
  brings it back. For a key-value store there are `KvStore` and `KvWrites`,
  for Mongo `Documents`.
- `Sim.together! [a, b, c, d]` runs the requests at the same time. Each one
  runs until it uses an effect (the clock, a query, ...), and then the seed
  picks which request goes on. A request inside a transaction always goes
  on until the transaction ends.
- `Sim.advance! 60000` moves the clock a minute forward. Every run starts at
  2023-11-14 22:13:20 UTC.

## Running them

The server crate runs them, in `server/tests/simulations.rs`:

```rust
{{#include ../../../examples/tutorial/notes/server/tests/simulations.rs:runner}}
```

and in `server/Cargo.toml` the tests turn on the `sim` feature of the
platform (the server itself doesn't carry the simulated world):

```toml
[dev-dependencies]
punk-server = { path = "...", features = ["sim"] }
```

An app made with `punk new server` has both already. Each run gets a
schema of its own in the test database, as the other tests do:

```
cd server
PUNK_TEST_POSTGRES=postgres://localhost/notes cargo test --test simulations
```

## A failure

Say the list forgot a note now and then. A simulation that fails says which
one, with which seed, and what it saw:

```
simulation "notes made at the same time are all kept" failed with seed 7 (PUNK_SIM_SEED=7 runs only that seed):
  - expected 4, got 3
```

`PUNK_SIM_SEED=7 cargo test --test simulations` runs that seed again, in the
same order, as often as you (or your agent) need to find the cause.

What `Sim.together!` finds is the kind of bug a test that sends one request
at a time never sees: a handler that reads a value, and then writes what it
computed from it, loses an update when another request writes in between.
[`test/server-abi/Roundtrip.punk`](https://github.com/eelcoh/punk/blob/main/test/server-abi/Roundtrip.punk)
has such a counter, and its simulation fails for some seeds and passes for
others. In Postgres the fix is to let the database compute the new value in
one statement (an `UPDATE` that adds one), not in the app.

One limit to know: a simulation never switches to another request inside a
transaction (the other request could wait for its locks), so in a
simulation a transaction always looks as if it ran alone. In Postgres, with
its default isolation, a transaction that reads a row and then writes it can
still lose an update to another one. Simulations find the races between
requests, not those between transactions.

Next: [Next steps](next.md).
