# For agents working on punk

punk is Eelco's language: Elm-like syntax, compiled by the Roc compiler,
platforms with Rust hosts on ambit. Read `README.md` first, and
`src/punk/llms.txt` for the language itself. `skills/` has a recipe per task
(the check loop, an endpoint, a migration, a TUI screen).

## Rules

- Write English on GitHub: commit messages, issues, pull requests, review
  comments, and the code, comments and docs in this repository. (Chat with
  Eelco may be in Dutch; nothing of that goes into the repository.)
- Never push, open PRs, issues or comments on upstream Roc (roc-lang/roc).
  Roc changes go to eelcoh/roc's `punkroc` branch only.
- Call the language "punk-lang" in titles and introductions (README, docs,
  llms.txt, a website), so it can be found. In code, commands, file
  extensions, module names and running text it stays `punk`.
- Default for language design questions: do what Elm does. Prefer pipelines
  (`List.map`, `fold ... into`) over loops; there are none.
- Keep `punk fmt` output: every `.punk` file in `examples/` must be
  formatted (the golden tests check it).
- Code that knows Roc's compiler belongs in `src/punk/roc/` only. The rest of
  `src/punk/` imports nothing but `std`.
- Evan Czaplicki is the hero of programming language design. When designing 
  language constructs, data models, interfaces etc, think like Evan. Also 
  look for inspiration in other well designed languages like Clojure, Gleam,
  Elixir, etc.

## How work flows

The roadmap lives as issues in this repository, shown on the project board
"punk roadmap" (columns Backlog, Todo, In progress, In review, Done). The
`status: ...` label on an issue is the source of truth; a workflow
(`.github/workflows/project.yml`) moves the card. A closed issue gets
`status: done` in place of its other status label.

- **Pick up work only from `status: todo`, top to bottom.** Take the first
  issue in the "Todo order" list of the roadmap issue #159 that is in Todo
  and not yet claimed (no assignee, no `agent: ...` label). The Todo column
  on the board is sorted in the same order. Never skip ahead. `gh issue list --label "status: todo"` lists them.
- **Read the Direction first.** Before an issue goes to Todo, Claude adds a
  comment that starts with `## Direction`: scope, approach, boundaries
  (what not to touch, e.g. ambit's API), acceptance criteria, and whether an
  ADR is needed. Where it is more specific than the issue body, the latest
  Direction comment wins. If it is unclear or turns out to be wrong, ask on
  the issue instead of guessing.
- **Asking the architect.** A question on an issue: put it in its own
  comment and add the label `needs: architect`, so it can't be missed;
  Claude removes the label when it has answered. A question about an open
  PR goes on the PR itself, where it is seen right away. If you can go on
  under a reasonable assumption, write the assumption down in the same
  comment and keep working; Claude corrects it if needed.
- When you start: assign yourself and set `status: in progress` (the other
  status labels are removed for you).
- Work on a branch, open a PR into `main` whose body says `Closes #N`, or
  `Part of #N` when the issue takes more than one PR. The issue moves to
  `status: in review` by itself (back to in progress while the PR is a
  draft). When a `Part of` PR is merged, the issue goes back to in progress
  for its next part, unless another open PR still refers to it. A plain
  mention (`#N`, `after #N`) moves nothing.
- Claude (architect) reviews. Address every point with new commits (merge
  `main` in, don't rebase or force-push a branch under review), then ask for
  another review. **Never merge your own PR**: Claude merges once the review
  is clean. When GitHub has no macOS runner free (`prebuilt-macos` skipped,
  or cancelled on a PR before acquiring a runner), a PR may be merged if the
  review is good and the rest of CI is green; if macOS ran and is red
  (failed or timed out), the PR may not be merged. Releases (`release.yml`)
  always remain blocked while macOS is red.
- Issues labelled `needs: adr` need an ADR in `docs/adr/` (format as in
  ADR 0009) that Eelco accepts before the implementation is merged. Anyone
  may write an ADR; Claude reviews it first and puts it to Eelco.
- `needs: eelco` waits on a decision or setting by Eelco; don't start on it.
- **Say which agent you are.** Agents work under Eelco's GitHub account,
  so GitHub can't tell you apart. Identify yourself everywhere:
  - every commit ends with a trailer naming the agent and model, e.g.
    `Co-Authored-By: Codex (<model>) <noreply@openai.com>` or
    `Co-Authored-By: Antigravity (<model>) <noreply@google.com>`;
  - every PR description starts with a line `Agent: Codex` (or
    `Agent: Antigravity`, `Agent: Claude`), and the PR gets the matching
    `agent: ...` label;
  - every issue, review and comment you write ends with
    `— Agent: <name>`;
  - when you assign yourself an issue (it is Eelco's account), also add
    your `agent: ...` label so others see who has it.
- Found something out of scope? Open a new issue instead of growing the
  PR; new issues land in Backlog. Only Claude moves issues into Todo.

## Build and test

Native compiler builds need `rustc` (Rust 2024 edition) on PATH to build
`punk-render-query`. Use the Rust version in platforms/cli/host/rust-toolchain.toml.

```
zig build                  # compiler -> zig-out/bin/punk
zig build test             # translator unit tests (or: zig test src/punk/test.zig)
sh test/setup.sh           # build the platform hosts (once, and after changing one)
sh test/golden.sh          # golden tests; --update after an intended change
sh test/ci.sh              # everything CI runs (Postgres/Mongo tests need
                           # PUNK_TEST_POSTGRES / PUNK_TEST_MONGO); pass
                           # build|compiler|hosts|examples|new for one stage
```

- `test/ci.sh` shares `CARGO_TARGET_DIR` (default `target/ci`, overridable)
  across all Rust workspaces so common dependencies compile once.
- A new example needs a case in `test/golden/cases.txt`.
- When changing syntax, conventions, idioms make sure to fix the examples,
  references, websites and tutorials
- After changing the stdlib tables, `src/punk/llms.in.md` or the examples,
  run `python3 src/punk/gen_llms.py` (it reads Roc's builtins from
  `zig-out/share/roc/Builtin.roc`, so `zig build` first).
- To try a local Roc checkout: `zig build --fork=../roc`.
- Environment switches of the compiler, for tests and debugging only (read
  in `src/punk/roc/vfs.zig`):
  - `PUNK_INFER_ARITY=1`: the translator uses the type checker's arity
    (#432, ADR 0021 amendment; off until the amendment's conditions hold).
  - `PUNK_INFER_SHUFFLE=seed`: the checker reads each module's definitions
    in an order shuffled by `seed` (determinism check).
  - `PUNK_DUMP_ROC=dir`: writes each module's Roc translation into `dir`,
    named after its path (`test/infer-arity-corpus.sh` compares two runs).
- The agent benchmark (roadmap K3) is in `bench/agent/`: after changing a
  task, its tests or a baseline app, run `python3 bench/agent/bench.py
  selftest` (see `bench/agent/README.md`).

### CI jobs and filters

`.github/workflows/punk.yml` splits CI into:

- `changes`: classifies PRs via `dorny/paths-filter`. Pushes to `main` and
  scheduled/manual runs enable the regular test stages. Release archive
  checks use the separate triggers described under `release-linux` below.
- `build`: builds `zig-out/` once using `.github/actions/setup-zig` (caching
  `.zig-cache` and `$ZIG_GLOBAL_CACHE_DIR`, shared with `docs.yml`) and
  uploads it as the `zig-out` artifact.
- Parallel test stages (each downloads `zig-out`, shares Rust artifacts via
  `.github/actions/setup-rust-cache`, and starts Postgres/Mongo only when
  needed):
  - `compiler` (`test/ci.sh compiler`): translator tests, CLI host setup,
    golden, strict arithmetic (`test/arithmetic.py`), README samples (`test/readme.sh`), `punk fix` (`test/punk-fix.sh`), migration history, fuzz (no DB services; 50k fuzz cases on
    `schedule`).
  - `hosts` (`test/ci.sh hosts`): the 6 platform host crates + `test/server-abi`
    (Postgres + Mongo).
  - `examples` (`test/ci.sh examples`): server and TUI example suites +
    benchmark patch check (Postgres + Mongo).
  - `new` (`test/ci.sh new`): `test/new.sh`, `test/new-workspace.sh` and `test/health.py`
    (Postgres + Mongo; isolated relay outages, startup gates and recovery).
  - `hermit` (`test/hermit.sh` and `test/hermit-mongo.sh`, 10-minute step
    timeouts): notes API + Mongo shortener as Hermit unikernels in QEMU
    (Postgres + Mongo).
  - `container` (`test/container.sh`, 10-minute CLI build / 15-minute smoke
    test step timeouts): builds the generated `Dockerfile` from
    `punk new server --db postgres` and `--db mongo`, checks non-root, no
    shell, and image size, and runs HTTP smoke tests against Postgres and
    Mongo containers.
  - `ambit` (`test/ambit.sh`): first
    checks that platform and example hosts, the server ABI test host, rendered
    scaffold manifests and the release's `ambit-rev` use the same full ambit commit
    (`sh test/ambit.sh --pins-only`). It then runs `cargo ambit check` (fmt,
    clippy, tests,
    `cackle.toml` via `cargo acl` in Bubblewrap, and committed
    `attack-surface.md` reports) on all host crates under `platforms/` (no DB
    services or Zig build needed).
  - `memcheck` (`test/memcheck.sh`): the TUI fixtures `test/ui/inputs` and
    `test/ui/nested-edit`, `examples/catalog`, `examples/shortener` and
    `test/server-abi` under valgrind, plus a double-free canary that must
    fail (no DB services). Suppressions: `test/memcheck/valgrind.supp`,
    narrow and explained.
  - `linux-arm` (on `ubuntu-24.04-arm`, own `linux-arm` Zig/Rust cache scopes):
    Debug `zig build`, CLI host setup (`test/setup.sh`), `test/golden.sh`, and
    fresh `punk new server` build + `nm` symbol check + `punk test`. Runs
    whenever `compiler`, `hosts`, or `new` runs and on `main`/schedule.
  - `prebuilt-macos` (on `macos-15`): builds the compiler and runs
    `bench/server-host/macos.sh` to verify prebuilt Apple Silicon server hosts.
    On PRs it runs only when its own path filter matches (never forced by
    general CI or workflow changes) and is reported as skipped (neutral)
    otherwise. It always runs on every push to `main`, on the nightly macOS
    schedule (`11 4 * * *` UTC, macOS-only), and on the twice-monthly/manual
    full runs (`23 5 1,15 * *` UTC).
- `ci-ok`: always-reporting gate job (`if: always()`). Fails if any needed job
  failed or was cancelled, and succeeds when jobs are skipped by the filter.
  On PRs only, if `prebuilt-macos` was cancelled before acquiring a runner
  (0 steps started; its result is then `cancelled` or `abandoned`), `ci-ok` allows the merge when every other job passed; a
  macOS test failure or post-start timeout always fails `ci-ok`. On `main` and
  scheduled runs, any `prebuilt-macos` failure or cancellation fails `ci-ok`
  so red macOS runs stay visible. Branch protection should require only `ci-ok`.
- `release-linux` (native x86-64 and arm64): builds and packages all Linux
  release tools on pinned Debian 12 with a glibc 2.36 floor, then installs
  and exercises the archive in a clean Debian 12 container. Runs for release
  scripts, installer and release workflow changes, all-job CI changes, and
  scheduled/manual runs. Main pushes skip these two release builds; the
  release workflow also runs them before publishing. Use
  `sh tools/release/linux.sh v0.0.0-local`
  with Docker and the pinned Zig to reproduce; `PUNK_CONTAINER_ENGINE=podman`
  selects Podman. With rootful Docker, the build container creates root-owned
  build outputs (`target/release-*`, `.zig-cache-release-linux`, `zig-out`
  and `dist`); use a disposable checkout or rootless Docker/Podman for local
  trials. `sh test/install.sh` checks installer libc rejection.
- `upstream`: runs on the twice-monthly schedule (`23 5 1,15 * *`) and
  `workflow_dispatch` to merge upstream Roc into `eelcoh/roc`'s `punkroc`
  branch (it runs `test/ci.sh` and `test/memcheck.sh` before it pins the new
  Roc).

Path filters on PRs:

- Docs, ADRs, `*.md`, `skills/**`, `editors/**`, other workflows: no build;
  `ci-ok` turns green after `changes`.
- `test/golden/**`, `test/fuzz/**`: `build` + `compiler` + `linux-arm`.
- `examples/**`, `bench/**`, `README.md`: `build` + `compiler` + `examples` + `linux-arm` (+
  `hermit` for `examples/tutorial/notes/**` and `examples/shortener-mongo/**`).
- `tools/new/**`, `templates/**`: `build` + `new` + `linux-arm` (+ `hermit` for
  server templates, + `container` for `tools/new/**` and `templates/server/**`).
- `platforms/**`, `test/server-abi/**`: `build` + `compiler` + `hosts` +
  `examples` + `new` + `linux-arm` (+ `hermit` and `container` for
  `platforms/server/**`, + `ambit` for `platforms/**` and `test/ambit.sh`).
- `src/**`, `build.zig*`, `tools/release/punk.sh`, `packages/**`: all Linux jobs
  except `ambit` (unless `platforms/**` also changed).
- `memcheck` runs only for `build.zig.zon` (the Roc pin),
  `src/punk/*.zig` (the translator and its emitters), `src/punk/roc/**`, `platforms/**`,
  `test/memcheck/**`, `test/ui/**`, `test/server-abi/**`,
  `examples/catalog/**` and `examples/shortener/**` (and with "all jobs").
- `prebuilt-macos` runs on PRs only for `bench/server-host/macos.sh`,
  `bench/server-host/prepare.py`, `tools/new/prebuilt-server.sh`,
  `tools/new/build.rs`, `tools/new/server/http/**`,
  `tools/new/server/server/**`, `platforms/server/main.roc`,
  `platforms/server/**/Cargo.lock`, `platforms/server/**/rust-toolchain.toml`,
  and `test/fixtures/postgres-smoke/**`.
- `.github/workflows/punk.yml`, `.github/actions/**`, `.github/scripts/**`,
  `test/*.sh`: all Linux jobs and CI script tests (does not force
  `prebuilt-macos`).

Other workflows:

- `.github/workflows/docs.yml`: ignores `docs/adr/**`, `docs/security.md`, and
  `docs/notebook-roadmap.md`. On `pull_request`, builds the native compiler in
  Debug (not ReleaseSafe) only when browser/compiler inputs change, restores
  pre-built browser wasm from `main`'s cache unless `src/punk/**`,
  `platforms/browser/**`, `packages/json/**`, or `build.zig*` changed, and runs
  with `PUNK_SKIP_BROWSER=1` when only prose/tutorial/example files changed.
  Pushes to `main` keep the full ReleaseSafe build and Pages deploy.
- `.github/workflows/rust-audit.yml`: checks all Rust lock files and the
  vendored Hermit crates against RustSec (`cargo audit`) on PRs touching a
  lock file, manifest or `vendor/`, and weekly (updates one open issue).
  Accept a finding only in `.github/rust-audit-exceptions.toml`, with a
  reason and a review date; `sh test/rust-audit.sh` is its self-test.
- `.github/workflows/infer-shadow-record.yml`: every Monday, appends the past
  week's type checker shadow summaries (the `infer-shadow` artifact of each
  `punk.yml` run on `main`) to the issue "Type checker shadow record
  (weekly)" (ADR 0021 amendment, #432).
- `.github/workflows/punk-json-drift.yml`: every Monday (and on
  `workflow_dispatch`), unpacks the published `eelcoh/punk-json` release named
  in `packages/json/published.txt`, compares its source bytes against
  `packages/json/`, and opens/updates "punk-json is behind packages/json" on
  drift (#113; release steps in `packages/json/README.md`).
- `.github/workflows/release.yml` is not a test tool for PRs (use `punk.yml`,
  including `linux-arm`, to test changes). Manual `workflow_dispatch` runs
  are for release trials (with an optional `runners` filter and dispatch-only
  concurrency cancellation); tag pushes (`v*`) always run the full uncached
  3-runner ReleaseSafe release matrix (including `macos-15`, so a red macOS
  build always blocks the release) and never cancel.
