# punk's tests

The platform punk programs run on is `platforms/cli` (see its README). Build
its host, and the host of upstream's `test/fx/platform` that some examples
use, once (and after changing a host), from the repository root:

```
zig build
sh test/setup.sh
```

## Golden tests

`golden.sh` runs every program in `examples/` and compares its output
(stdout, exit code and any file it writes) with `golden/expected/`. Which
program runs with which input is in `golden/cases.txt`; a new example without
a case there makes the test fail.

```
zig build
sh test/setup.sh
sh test/golden.sh            # check
sh test/golden.sh --update   # after an intended change in output
```

A server app (`examples/shortener/`) can't run as a program: `golden.sh`
only type-checks it. Its own crate runs it against ambit's spec:

```
zig build
(cd examples/shortener/.punk/host && cargo test)
```

## Server ABI round trips

The ABI tests link a compiled punk app with the Rust server host and run
requests with in-memory SQL and Mongo capabilities. They check what crosses
the boundary in both directions, including typed cells, nested documents,
counts, and error records. The tests need no database services.

```
zig build
(cd test/server-abi && cargo test --locked)
```

The `punk` workflow (`.github/workflows/punk.yml`) runs these, together
with `zig test src/punk/test.zig` and the `cargo test`s of the platform hosts and
the shortener, on every push to and PR into `main`. On the 1st and
15th of each month it also merges upstream Roc's `main` into eelcoh/roc's
`punkroc` branch, runs the same tests, and opens a PR that moves the pin only
when they pass (or an issue when they do not).
