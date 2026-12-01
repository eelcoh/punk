# ADR 0002: Compiler-Generated Review Briefs (`punk review`)

- **Status**: Proposed (implements [#102](https://github.com/eelcoh/punk/issues/102); advances [#56](https://github.com/eelcoh/punk/issues/56), [#52](https://github.com/eelcoh/punk/issues/52), and K6)
- **Context**: Track 3 ("humans can understand" — making review of AI-generated diffs fast and trustworthy)

## Context

In punk-lang, agents write most application code while humans design, audit, and approve changes. Reading a raw git diff of an agent PR still forces a human to mentally reconstruct four high-stakes questions:

1. **Capabilities & limits**: Did the PR grant new declared capabilities in `punk.toml`, use new capabilities in code, or raise/remove `[limits]`?
2. **Data & authorization (RLS)**: Did any `table` key, column, or row-level security policy (`read` / `insert` / `update` / `delete`) change—especially removing data, changing keys/types, or widening from `nobody` to a rule or from a rule to `everyone`?
3. **Dependencies & public API**: Did `[packages]` add or change a URL/hash? Did any module remove or change exposed function signatures, or expose constructors of a previously opaque type (`Type` -> `Type(..)`)?
4. **Tests**: How many `expect` and `expect!` tests exist, and did any disappear?

Mainstream languages cannot produce a reliable answer to these questions statically because effects, SQL queries, and authorization checks are arbitrary runtime code. punk knows all of them in the translator (`src/punk/`).

## Options Considered

### Option A: Pure-Zig standalone `punk review` over `src/punk/` (chosen)
Build `src/punk/review.zig` + `libexec/punk-review` on top of the translator (`mod.capabilitiesAt`, `translate.punkInterfaceStrict`, `translate.parseItems`, `capabilities.parseManifest`), dispatched via `tools/release/punk.sh` alongside `punk-fmt`.

- *Pros*: Zero Roc compiler dependency (fast to build and test; stays completely outside `src/punk/roc/`); deterministic Markdown and JSON output; fails closed on any syntax, manifest, import, or RLS error.
- *Cons*: Relies on explicit type annotations (already enforced by P201 on exposed module values) rather than Roc's full inferred types for unannotated internal definitions.

### Option B: Integrate into the Roc compiler seam (`src/punk/roc/cli.zig`)
Run full Roc typechecking before generating the review brief.

- *Pros*: Could also show inferred types on unannotated top-level values in apps.
- *Cons*: Couples `punk review` to Roc builds/downloads (slower, harder to run in lightweight CI jobs, larger seam surface to maintain on upstream Roc merges).

### Option C: External Python/JS script reading `capabilities.json` and `schema.sql`
Diff only the generated artifacts (`capabilities.json`, `schema.sql`, `punk.toml`).

- *Pros*: Minimal code.
- *Cons*: Misses public module API diffs (`#56`), opaque type constructor exposure (`#52`), `expect`/`expect!` test counts, and single-file app header packages; silently stale whenever artifacts haven't been regenerated.

## Decision

Adopt **Option A**: a standalone, pure-Zig `punk review` command (`src/punk/review.zig` + `libexec/punk-review`) that fails closed on any analysis error:

- **Single-target audit**: `punk review App.punk [--json]`
  Emits a deterministic Markdown or JSON brief covering platform, `[packages]` (from `punk.toml` or an `app` header), `[limits]`, declared `punk.toml` capabilities, used capabilities, tables (key, columns, compiled RLS policies), exposed module APIs (with explicit `opaque` vs. constructor-exposed types), and `expect` / `expect!` counts.
- **Base-vs-head PR diff**: `punk review --base BASE.punk HEAD.punk [--json]`
  Compares two snapshots and outputs both Markdown and complete JSON diffs, explicitly flagging security-relevant and breaking changes with `[!]`:
  - Newly declared `punk.toml` capabilities or newly used capabilities
  - Added or changed `[packages]` sources
  - Removed or raised `[limits]`
  - Removed tables, changed table keys, removed or type-changed columns, new tables allowing `everyone`, and widened or altered RLS policies
  - Removed modules, removed or signature-changed exposed values/types, and opaque types becoming transparent (`Type` -> `Type(..)`)
  - Decreased test counts

## Consequences

- **Fail-closed guarantee**: Any syntax error in the entry file, `punk.toml`, an imported `.punk` module, or an RLS rule causes `punk review` to exit non-zero with a file/line/column diagnostic rather than producing a misleading diff.
- **Safe PR comment rendering**: Inline code spans in Markdown dynamically escape backticks and line breaks so agent-written code cannot break PR comment formatting.
- **Composable with future tooling**: Complete JSON diff output provides the structured foundation for CI PR comments, `#56` package API diff checks, and `#61` visual HTTP/API documentation.
- **Non-goals (v1)**: Automatic git worktree checkout (callers pass `--base <path>` and `<head>` explicitly) and Roc-inferred types on unannotated private values.
