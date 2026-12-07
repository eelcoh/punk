# ADR 0015: Project Layout, Hidden Rust Hosts, and Project Commands

- **Status**: Accepted (2026-12-03 – 2026-12-04; implemented in [#124](https://github.com/eelcoh/punk/pull/124), [#125](https://github.com/eelcoh/punk/pull/125), and [#127](https://github.com/eelcoh/punk/pull/127))
- **Context**: Tooling (roadmap G, [#123](https://github.com/eelcoh/punk/issues/123)), CLI/TUI/server developer onboarding, single-file ergonomics

## Context

In punk-lang, a developer or agent should be able to create an app with `punk new` and immediately run, build, and test it with `punk` commands—without touching Rust boilerplate or learning Roc's CLI flags. Before [#124](https://github.com/eelcoh/punk/pull/124), [#125](https://github.com/eelcoh/punk/pull/125), and [#127](https://github.com/eelcoh/punk/pull/127), four friction points stood in the way:

1. **Roc flags in `punk --help`**: `punk --help` passed straight through to Roc, exposing Roc-specific options instead of punk commands.
2. **Inconsistent top-level layout**: `punk new` wrote `<App>.punk` directly in the project root instead of `src/`, and placed generated Rust host crates prominently at top-level `tui/` or `server/` directories—making generated Rust look like primary user code.
3. **Fragmented commands per platform**: CLI apps were invoked by explicit file (`punk run App.punk`, which also defaulted to Roc's dev watch loop instead of running once), whereas TUI and server apps required entering `tui/` or `server/` and running `cargo run`, `cargo build`, or `cargo test`.
4. **Mandatory Postgres on new servers**: `punk new server` always wired up PostgreSQL, so a brand-new server could neither start nor pass its API tests until a local Postgres instance and test database were configured.

Constraints:

- Explicit single-file invocations (`punk run FILE.punk`, `punk build [--output=PATH] FILE.punk`, `punk test FILE.punk`) must keep working for standalone scripts and quick checks.
- Existing projects using the older `tui/` or `server/` host directories must keep building, running, testing, and building container images without a forced flag-day migration.
- Container (`Dockerfile`) and Hermit unikernel (`unikernel.sh`) builds must continue working with the new layout.
- No changes to upstream Roc (`roc-lang/roc`) or `ambit`'s API.

## Options considered

### 1. Project layout and Rust host location

#### A. Keep `<App>.punk` and `tui/` / `server/` at the project root

- *Pros*: Zero migration for older scaffolds; Rust host files are immediately visible when custom host code is desired.
- *Cons*: Violates the goal that punk programmers should not have to edit Rust; mixes application sources with root metadata (`punk.toml`, `README.md`, `AGENTS.md`); gives each platform a different root layout.

#### B. Move hosts to platform-specific hidden folders (`.tui/`, `.server/`) or `lib/`

- *Pros*: Removes `tui/` and `server/` from top-level source listings.
- *Cons*: Platform-specific hidden directory names diverge between TUI and server projects; `lib/` still looks like user-maintained library code.

#### C. Unified `src/` sources, `punk.toml` at root, `.punk/host/` for Rust hosts, and `build/<app-name>` for binaries (chosen)

- `punk new cli|tui|server <name>` writes `punk.toml` (`[app]` with `name`, `platform`, and `main = "src/Main.punk"`), `src/Main.punk`, `README.md`, `AGENTS.md`, and `.claude/skills/`. Generated server artifacts (`src/capabilities.json`, and `src/schema.sql` when Postgres is enabled) live next to `src/Main.punk`.
- Hosted platforms (`tui` and `server`) place their generated Rust host crate in `.punk/host/`.
- Compiled binaries from `punk build` go into `build/<app-name>` (gitignored alongside `target/`), falling back to the stem of `[app].main` when `[app].name` is omitted, and rejecting path separators or `.`/`..` in `[app].name`.
- *Pros*: One predictable layout across CLI, TUI, and server projects; generated Rust is out of the way under `.punk/host/`; clear separation between source (`src/`), manifest (`punk.toml`), host internals (`.punk/host/`), and build output (`build/`).
- *Cons*: Relative paths inside `punk.toml` (`[app].platform`, `[packages]`) must be rebased from the project root to `[app].main`'s directory when generating the Roc app header; older projects with `tui/` or `server/` require a fallback path.

### 2. Project commands and CLI help

#### A. Keep delegating directly to Roc and Cargo

- *Pros*: No extra dispatcher binary.
- *Cons*: Users must know Roc flags, explicit file paths, and Cargo invocations per platform; `punk run` on a CLI app stays stuck in Roc's dev watch loop.

#### B. Introduce new verbs (`punk make`, `punk dev`) or `dist/` output

- *Pros*: Clearly distinguishes project mode from single-file mode.
- *Cons*: Adds redundant verbs for the same three workflows (`run`, `build`, `test`) that single-file mode already uses.

#### C. Project-aware `punk run`, `punk build`, and `punk test` via `libexec/punk-project`, with punk-only top-level help (chosen)

- `tools/release/punk.sh` prints a punk-only command list for `punk --help` and concise usage for `punk run --help` and `punk build --help`.
- Bare `punk run` (and `punk run -- ARGS...`), `punk build`, and `punk test` dispatch to `libexec/punk-project` (`src/punk/project_cli.zig`), which reads `[app]` from `./punk.toml`:
  - **`cli` apps** ([#124](https://github.com/eelcoh/punk/pull/124), [#127](https://github.com/eelcoh/punk/pull/127)): `punk run` executes the app once via Roc's `--opt=interpreter` (`src/punk/roc/project_run.zig`) rather than entering watch mode; `punk build` passes `--output=build/<app-name>` to the compiler; `punk test` runs inline `expect` tests on `[app].main`.
  - **`tui` and `server` apps** ([#125](https://github.com/eelcoh/punk/pull/125), [#127](https://github.com/eelcoh/punk/pull/127)): `punk-project` resolves `.punk/host/Cargo.toml` (falling back to legacy `tui/Cargo.toml` or `server/Cargo.toml`), runs `punk check` on `[app].main` first so punk errors report cleanly before Cargo compiles Rust, and invokes Cargo in the host directory. `cargo build --message-format=json-render-diagnostics` locates the built binary even with a custom `CARGO_TARGET_DIR`. `punk run` executes that binary from the **project root** (passing through `-- ARGS...`) so relative file paths work there; `punk build` copies it to `build/<app-name>`; `punk test` changes into the host directory and runs `cargo test`.
- Explicit file invocations (`punk run FILE.punk`, `punk build FILE.punk`, `punk test FILE.punk`) continue to go straight to the compiler.
- *Pros*: One workflow (`punk run`, `punk build`, `punk test`) across every app kind; fast punk diagnostics before Rust builds; clean separation between project commands and single-file commands.
- *Cons*: Adds a small Zig dispatcher binary (`libexec/punk-project`) and keeps Cargo as a runtime prerequisite for TUI and server builds.

### 3. Default database in `punk new server`

#### A. Always scaffold PostgreSQL wiring

- *Pros*: Matches full database-backed apps (like the Notes tutorial) out of the box without a second step.
- *Cons*: `punk new server hello && cd hello && punk run` fails without a running Postgres server; pure HTTP/proxy/stateless servers inherit unused database crates, schema files, and test setup.

#### B. HTTP-only server by default, with `--db postgres` opt-in (chosen)

- `punk new server <name>` ([#127](https://github.com/eelcoh/punk/pull/127)) scaffolds an HTTP server (`GET /hello`) whose `punk run`, `punk build`, `punk test`, `Dockerfile`, and Hermit unikernel build work immediately with no external database (API tests and simulations run in memory).
- `punk new server --db postgres <name>` adds the Postgres host dependency, `src/schema.sql`, `[capabilities.postgres]` in `punk.toml`, Postgres environment lines in `unikernel.sh`, and the database-backed test runner.
- *Pros*: Zero-friction first run and test for any new server; keeps database dependencies and capabilities opt-in.
- *Cons*: Requires a clear path to add a database to an existing HTTP-only server later (tracked in [#128](https://github.com/eelcoh/punk/issues/128)).

## Decision

Adopt **1C**, **2C**, and **3B**:

1. All new apps (`cli`, `tui`, `server`) place `punk.toml` at the root and application code at `src/Main.punk`, with relative `[app].platform` and `[packages]` references in `punk.toml` resolved from the project root and rebased to the entry module's directory.
2. Hosted apps (`tui`, `server`) place their generated Rust host under `.punk/host/`. Project commands and the server `Dockerfile` also recognize legacy `tui/` and `server/` host directories.
3. Bare `punk run [-- ARGS...]`, `punk build`, and `punk test` operate on the current project's `punk.toml` via `libexec/punk-project`, writing binaries to `build/<app-name>`, preflighting `punk check` before Cargo builds, running hosted binaries from the project root, and running CLI projects once (`--opt=interpreter`). `punk --help` lists punk commands only.
4. `punk new server` creates an HTTP-only server by default; `punk new server --db postgres` opts in to PostgreSQL wiring, migrations, and database-backed tests.

## Consequences

- Every app scaffold (`cli`, `tui`, `server`) shares the same directory layout and `punk run` / `punk build` / `punk test` workflow.
- Existing single-file workflows and older `tui/` / `server/` host layouts continue to work without breaking existing apps or container builds.
- Generated `.punk/host/` directories are currently created by `punk new` and committed to the project repository (only `target/` and `/build/` are in `.gitignore`).
- Package sources were aligned to the same `src/` convention in [ADR 0016](0016-package-source-directory.md) ([#126](https://github.com/eelcoh/punk/pull/126)).
- Open follow-ups:
  - [#128](https://github.com/eelcoh/punk/issues/128): Designing and implementing how to add database capabilities (`punk add db postgres|mongo`) to an existing HTTP-only server after creation (tracked for its own ADR).
  - [#123](https://github.com/eelcoh/punk/issues/123): Remaining CLI and host lifecycle work from the issue's Direction—generating `.punk/host/` on demand instead of committing it, adding `punk eject host` for custom Rust hosts, stripping Roc-only flags from remaining subcommand `--help` outputs, and migrating older project layouts automatically.
  - [#135](https://github.com/eelcoh/punk/issues/135): Updating existing examples in `examples/` to match the `src/` and `.punk/host/` project layout.
  - [#151](https://github.com/eelcoh/punk/issues/151): Mongo-backed servers on the Hermit unikernel (and future `--db mongo` parity in `punk new server`).
