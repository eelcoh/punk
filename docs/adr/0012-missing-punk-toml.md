# ADR 0012: Require `punk.toml` for Server Apps

- **Status**: Accepted (2026-12-06)
- **Context**: Security model T5 (`docs/security.md`), [#158](https://github.com/eelcoh/punk/issues/158) (split out of [#92](https://github.com/eelcoh/punk/issues/92)), single-file ergonomics ([#86](https://github.com/eelcoh/punk/issues/86))

## Context

In punk-lang, `punk.toml` is the reviewed manifest of what an app **may** do:
platform capabilities (`clock`, `random`, `log`, `kv`, `files`, Postgres tables
and operations, Mongo collections, outbound HTTP origins) and resource limits
(`memory`, `request-memory`, `request-timeout`, `request-body`). Rule **P501**
checks that every module stays inside those grants, and `punk check --schema`
writes `capabilities.json` from them so the server host and wiring enforce
limits, Postgres `GRANT`s ([ADR 0004](0004-deploy-capability-grants.md)),
outbound HTTP allow-lists ([ADR 0005](0005-outbound-http-capability.md)), and
Linux Landlock grants.

Today, however, `checkManifest` in `src/punk/translate.zig` returns silently
when no `punk.toml` is found:

```zig
const text = r.manifest(r.ctx, e.a, is_app) orelse return;
```

As a result, an app without a `punk.toml` is **not checked against P501 at
all** (`docs/security.md` T5). The safest path is opt-in: a server app created
by hand with an inline `app [...]` header and no `punk.toml` — or a PR that
accidentally deletes `punk.toml` next to such an app — compiles and builds with
exit code 0 and zero capability checks.

At the same time, single-file programs with an explicit `app [...] { ... }`
header are intentionally supported ([#86](https://github.com/eelcoh/punk/issues/86)).
A survey of the repository shows a sharp split across platforms:

- **`server` apps**: every real example (`examples/shortener*`, `examples/notes`,
  `examples/todos`, `examples/tutorial/notes*`) and `punk new server` already
  have a `punk.toml`. The only `platform "server"` files without one are the
  internal ABI test fixture (`test/server-abi/Roundtrip.punk`) and a formatter
  test fixture (`test/golden/fmt/server/Server.punk`, which is only run through
  `punk fmt` and `punk check --schema`).
- **`tui` apps**: every example (`examples/counter`, `examples/library`,
  `examples/tutorial/shopping`) and `punk new tui` already have a `punk.toml`.
  The only `platform "tui"` file without one is a fuzz regression fixture for
  `punk fmt` (`test/fuzz/found/fmt-empty-span.punk`).
- **`cli` scripts**: many single-file scripts intentionally live without a
  `punk.toml`, often sharing one folder (`examples/aoc2024/Day01..11.punk`,
  `examples/platform/{io,lines,caps}.punk`, `examples/elm.punk`,
  `examples/hermit/hello.punk`, `test/golden/fix/*.punk`,
  `tools/new/package/test/PackageTest.punk`). Six of those (`io`, `lines`,
  `caps`, `Day01`, `Day10`, `hermit/hello`) use `File`, `Clock`, or `Random`.
  The `cli` host already restricts file access at runtime to paths passed on
  the command line and has no databases or outbound HTTP.

Constraints:

- Closing T5 means a `server` app must not compile or build without a
  `punk.toml` manifest.
- `punk check --json` fixes must never silently escalate privileges (per
  `src/punk/llms.in.md`, widening `punk.toml` grants is always a human-reviewed
  change).
- Single-file `cli` scripts and `punk fmt` must keep working without friction.
- `punk check --schema` must continue to bootstrap a `punk.toml` when invoked
  explicitly on an app that does not have one yet.

## Options considered

### A. Error for `server` apps without `punk.toml` (with a zero-capability fix in `punk check --json`), optional for single-file `cli` and `tui` apps (chosen)

When translating an app with an inline `app [...]` header whose platform is
`"server"` and `locateAppManifest` finds no `punk.toml`, fail compilation with
a new rule code **P503** at the `app` header:

```
P503: a server app needs a punk.toml next to it to declare its capabilities:
create one with no capabilities, or run 'punk check --schema <file>' to start
one from what the app uses
```

Concretely:

1. **Rule code `P503`**. Keeps `P502`'s existing meaning ("`punk.toml` is one
   punk can read") intact (`src/punk/rules.zig`: a code never changes meaning)
   and lets tools distinguish a missing manifest from a syntax error inside an
   existing one without parsing message text.
2. **Scope of `P503`**: applies only to files with an inline `app [...]` header
   on the `server` platform. Since `#86`, a header-moved app (`module X
   exposing (...)` whose `[app] platform/main` lives in `punk.toml`) cannot
   identify its platform at all without `punk.toml` and already fails closed
   today: project commands (`punk run`/`build`/`test` without a file) fail in
   `src/punk/project_cli.zig` (`run 'punk <cmd>' in a project directory with a
   punk.toml, or pass a .punk file`), and passing the file directly fails in
   Roc because the file has no `app` header / platform (`Platform.*` imports
   are not in scope and Roc refuses to build a plain module as an app).
3. **Zero-capability fix in `punk check --json`**. Attach a structured `fix`
   whose single edit targets the sibling `punk.toml` (`line: 1, column: 1,
   endLine: 1, endColumn: 1, oldText: ""`) with a minimal manifest granting **no
   capabilities**:
   ```toml
   # What this app may do. The compiler checks that the code stays inside
   # it (rule P501): a feature that needs more is a change to this file,
   # which a person reviews. `punk check --schema` writes what the code
   # uses now to capabilities.json.

   [capabilities]
   clock = false
   random = false
   log = false
   kv = false
   files = "none"
   ```
   - Deliberately omits `[app] platform/main` so the file's existing `app [...]`
     header remains valid (adding `[app] platform/main` would immediately trip
     P502 on the next check).
   - Grants **zero** capabilities, so an agent applying the fix automatically
     can never escalate privileges: any effect the server uses immediately
     produces normal P501 errors naming the exact grants for a human to review.
   - `FixText.EditText` (`src/punk/mod.zig`) gains an optional `file` override
     (reusing the existing `"file"` field on every edit object in
     `src/punk/roc/json.zig`); an edit with `line: 1, column: 1, endLine: 1,
     endColumn: 1, oldText: ""` on a non-existent `file` creates that file.
4. **Human bootstrap (`punk check --schema`) unchanged**. `usesWith` and
   `schemaAt` do not run `checkManifest`, so running `punk check --schema
   App.punk` explicitly on a new server app still writes `capabilities.json`
   and a starter `punk.toml` from current uses.
5. **`punk fmt` unchanged**. `punk fmt` formats syntax without running
   `checkManifest`, so formatting scratch server files (including
   `test/golden/fmt/server/Server.punk`) works without `punk.toml`.
6. **`punk review` fails closed**. `src/punk/review.zig` also reports `P503`
   when a `server` app has no `punk.toml`, so deleting `punk.toml` in a PR
   cannot silently strip capability auditing from `punk review`.
7. **`cli` and `tui` stay optional without `punk.toml`**. Scoped to `server`
   apps only because T5's trust boundary is the network-facing server host.
   Single-file `cli` scripts and `tui` apps keep compiling without `punk.toml`,
   while `punk new cli` and `punk new tui` continue to scaffold a `punk.toml`
   so every scaffolded project is checked by P501.
8. **Standalone modules and packages**. Library modules and helper modules
   without an `app` header do not declare a platform and are not checked for
   `P503`; they are checked through their enclosing app (which has `is_app ==
   true`) or inherit the nearest enclosing `punk.toml` as today.

- *Pros*: Closes the T5 opt-in gap completely for every server app (including
  zero-capability servers and accidental deletions of `punk.toml`). Safe,
  privilege-free auto-fix in `punk check --json`. Zero disruption to
  single-file `cli` scripts, `tui` sketches, AoC examples, or `punk fmt`.
  Minimal repository churn (only `test/server-abi/punk.toml` and a few unit
  tests in `src/punk/test.zig`).
- *Cons*: Small extension to `FixText.EditText` / `test/golden/fix/apply.py`
  for sibling-file creation edits; a standalone `cli` or `tui` app without
  `punk.toml` remains unchecked by P501 (mitigated by the `cli` host's
  command-line path capability model and `punk new` scaffolding `punk.toml`).

### B. Warning everywhere when `punk.toml` is missing

Emit a compiler warning (exit code 0) whenever any app lacks a `punk.toml`.

- *Pros*: Zero breaking changes for existing examples or tests; nudges authors
  toward creating `punk.toml`.
- *Cons*: **Does not close T5**: a `server` app without `punk.toml` still
  compiles, builds, and deploys with exit code 0 and zero P501 enforcement.
  Noisy on every single-file `cli` script (`examples/aoc2024/*`,
  `examples/elm.punk`), training authors to ignore warnings. Also requires new
  warning plumbing in `src/punk/translate.zig` and `src/punk/mod.zig` (which
  currently only report hard errors) for a weaker guarantee.

### C. Implicit empty manifest everywhere (no capabilities granted)

When `punk.toml` is absent, treat it as an empty `Manifest` (`clock = false`,
`random = false`, `log = false`, `kv = false`, `files = "none"`, no Postgres,
Mongo, or HTTP) on every platform so any capability use fails with **P501**.

- *Pros*: Uniform fail-closed default across all platforms, including `cli`
  scripts that touch files or the clock. Pure `Stdout`/`Stdin` scripts still
  compile without a manifest.
- *Cons*:
  - **Breaks single-file `cli` scripts** that read input files or check the
    clock (`examples/platform/{io,lines,caps}.punk`,
    `examples/aoc2024/Day01.punk`, `examples/aoc2024/Day10.punk`,
    `examples/hermit/hello.punk`), which share directories where a single
    `punk.toml` cannot cleanly describe multiple apps — undermining `#86`.
  - **Misses zero-capability `server` apps**: a server that uses no
    capabilities yet compiles without a `punk.toml`, leaving no reviewed
    manifest for `[limits]` or future capability diffs.
  - **Confusing diagnostic**: P501 messages say "`punk.toml` doesn't allow it"
    when no `punk.toml` exists on disk, requiring a separate missing-manifest
    message and fix anyway.

## Decision

Adopt **Option A**, scoped to `server` apps only:

1. Every app on the `server` platform must have a `punk.toml` manifest; missing
   it is a compile error (**P503**) in `punk check`, `punk build`, `punk test`,
   and `punk review`.
   - **Scope of P503**: P503 applies only to files with an inline `app [...]`
     header on the `server` platform. Header-moved apps (`module X exposing
     (...)` whose `[app] platform/main` lives in `punk.toml`) cannot exist as
     apps without `punk.toml` and already fail closed when `punk.toml` is
     deleted (project commands fail in `project_cli.zig`, and passing the file
     directly fails in Roc because it has no `app` header or platform).
2. `punk check --json` attaches a safe fix for `P503` that creates a sibling
   `punk.toml` granting **no capabilities** (keeping the app's existing header
   valid and immediately engaging P501).
3. Single-file `cli` and `tui` apps remain allowed without a `punk.toml`; when
   a `punk.toml` is present (as created by `punk new cli` and `punk new tui`),
   P501 checks them as before.
4. `punk check --schema` and `punk fmt` continue to work without an existing
   `punk.toml`.

## Consequences

- **`docs/security.md` T5**: remove the "an app without a `punk.toml` is not
  checked" gap for servers; state clearly that every `server` app requires a
  `punk.toml` (P503), while single-file `cli` and `tui` apps remain optional.
- **Compiler (`src/punk/`)**:
  - Add rule `P503` in `src/punk/rules.zig` and enforce it in `checkManifest`
    (`src/punk/translate.zig` / `src/punk/mod.zig`) and `src/punk/review.zig`
    for inline `platform "server"` apps when `locateAppManifest` returns `null`.
  - Add optional `file` on `FixText.EditText` (`src/punk/mod.zig`,
    `src/punk/roc/json.zig`) so `P503` emits the zero-capability `punk.toml`
    creation fix in `punk check --json`, and update `test/golden/fix/apply.py`
    to respect `edit["file"]` and file creation.
- **Tests & examples**:
  - Add `test/server-abi/punk.toml` so `test/server-abi/Roundtrip.punk`
    compiles under P503 and exercises P501 end-to-end.
  - Update the handful of `platform "server"` translator tests in
    `src/punk/test.zig` that pass a `Resolver` without a `punk.toml`, and add
    unit + golden tests covering P503 error, the `punk check --json` creation
    fix (followed by P501 on capability use), `punk review` failing closed, and
    single-file `cli` scripts continuing to work without `punk.toml`.
- **Docs**: update `docs/security.md`, `src/punk/llms.in.md`, and regenerated
  `src/punk/llms.txt` (`P503` in the rules table and `--json` fix creation
  semantics).
