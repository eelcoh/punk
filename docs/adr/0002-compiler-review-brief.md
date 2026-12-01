# ADR 0002: Compiler-Generated Review Briefs (`punk review`)

- **Status**: Accepted (implements [#102](https://github.com/eelcoh/punk/issues/102); advances [#56](https://github.com/eelcoh/punk/issues/56), [#52](https://github.com/eelcoh/punk/issues/52), and K6)
- **Context**: Track 3 ("humans can understand" — making review of AI-generated diffs fast and trustworthy)

## Context

In punk-lang, agents write most application code while humans design, audit, and approve changes. Reading a raw git diff of an agent PR still forces a human to mentally reconstruct four high-stakes questions:

1. **Capabilities & limits**: Did the PR grant new platform effects (`clock`, `random`, `log`, `kv`, `files`), Postgres table operations, Mongo collections, or change `[limits]`?
2. **Data & authorization (RLS)**: Did any `table` schema, `migrate` block, or row-level security policy (`read` / `insert` / `update` / `delete`) change—especially widening from `nobody` to a rule, or from a rule to `everyone`?
3. **Dependencies & public API**: Did `[packages]` add or change a URL/hash? Did any module change exposed function signatures, remove exports, or expose constructors of a previously opaque type (`Type` → `Type(..)`)?
4. **Tests**: How many `expect` and `expect!` tests exist, and did any disappear?

Mainstream languages cannot produce a reliable answer to these questions statically because effects, SQL queries, and authorization checks are arbitrary runtime code. punk knows all of them in the translator (`src/punk/`).

## Decision

Add a standalone, pure-Zig `punk review` command (`src/punk/review.zig` + `libexec/punk-review`, dispatched by `tools/release/punk.sh` like `punk-fmt`):

- **Single-target audit**: `punk review App.punk [--json]`
  Produces a concise, deterministic Markdown (or JSON) brief summarizing the app's platform, `[packages]`, capabilities, `[limits]`, tables (columns, keys, RLS policies), exposed module APIs (including opaque vs. transparent types), and test counts.
- **Base-vs-head PR diff**: `punk review --base BASE.punk HEAD.punk [--json]`
  Compares two snapshots and outputs only what changed, explicitly flagging security-relevant escalations with `[!]`:
  - Newly added capabilities or table operations
  - Widened or modified RLS policies (`nobody → rule`, `nobody → everyone`, `rule → everyone`, or changed rule predicate)
  - Added or changed `[packages]` sources
  - Opaque domain types becoming transparent (`Type` → `Type(..)`)
  - Removed or signature-changed exposed values/types

### Architecture

- Lives entirely in `src/punk/` (`std` only; zero Roc compiler dependency), reusing `mod.capabilitiesAt`, `translate.punkInterface`, `translate.parseItems`, and `capabilities.parseManifest`.
- Built as `zig-out/libexec/punk-review` in `build.zig`, dispatched via `tools/release/punk.sh`, and packed into releases by `tools/release/package.sh`.
- Output is sorted and deterministic so it can be tested directly, diffed cleanly, or posted as a PR comment in CI.

## Non-Goals (for v1)

- Semantic type inference beyond punk's own annotations (P201 already requires annotations on all exposed module values).
- Automatic git worktree orchestration (callers or CI workflows pass `--base <path>` and `<head>` explicitly, keeping the binary simple and filesystem-only).
- Interactive HTML rendering (JSON output provides the structured input for `#61` visual HTTP/API viewers).
