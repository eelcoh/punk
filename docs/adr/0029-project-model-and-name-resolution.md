# ADR 0029: One Project Model and Resolved Names, Failing Closed

- **Status**: Accepted (2026-12-22)
- **Context**: [#340](https://github.com/eelcoh/punk/issues/340) (this ADR), [#339](https://github.com/eelcoh/punk/issues/339) (step a, done in [#344](https://github.com/eelcoh/punk/pull/344)), [#342](https://github.com/eelcoh/punk/issues/342), [#343](https://github.com/eelcoh/punk/issues/343), [#355](https://github.com/eelcoh/punk/issues/355) (punk's own type inference, in shadow)
- **Related**: [ADR 0021](0021-keep-roc-as-backend.md) (Roc stays the backend), [ADR 0024](0024-query-ir-rendered-by-platform.md) (the same move for queries: typed data instead of text), [ADR 0015](0015-project-layout-and-commands.md) (project layout, `.punk/`), [ADR 0012](0012-missing-punk-toml.md) (`punk.toml` required for servers), [ADR 0004](0004-deploy-capability-grants.md) (capabilities derived from the program)

## Context

punk translates each module to Roc. On the way it changes calls, which it
can only do correctly when it knows what a name is:

- **Argument order.** punk takes the value it works on last, as Elm does. A
  Roc module or platform function takes it first. So `List.map f xs` and
  `Element.el attrs child` become calls with their arguments moved (the
  "boundary order").
- **Zero-argument values.** A definition without arguments is a value in
  punk, as in Elm (`ten = 10`, `Font.bold`). Some Roc platform modules define
  such a value as a function of `()` (`Font.bold = || ...`), so the
  translator adds the call; the resolver records which ones.
- **Tags as functions.** `Sub.onKey Pressed` passes a tag as a function. Roc
  wants a lambda, so the translator writes one, and for that it needs the
  tag's arity.
- **Tags of other modules.** punk writes `Ids.LinkId` and Roc wants
  `Ids.LinkId.LinkId`.

Today all of this is decided by **looking names up as strings**, while the
text is being written out. `src/punk/translate.zig` keeps a map from import
alias to module interface. For `X.y` it splits at the last dot, looks up
`X`, then `y`. When a lookup fails, the code returns `null` and the name is
written out unchanged (`calleeArity`, `checkExposedAt`, `tagName`). Nothing
reports it. The mistake comes back later as a Roc type error about a
function the user never wrote, in Roc's spelling.

Each of these bugs came from that design:

- #339: a sibling module did not get the platform, so `Element.el` kept
  punk's argument order and `Font.bold` was not called. Step (a) of this ADR,
  one context path for every module (`src/punk/project.zig`), fixed it.
- #342: `punk check src/View.punk` checks a sibling on its own, without its
  project, and gives Roc errors. The VS Code extension does this on every
  save.
- #343: an imported tag can't be passed as a function, because an interface
  keeps tag names but not their arity. And `Model`/`Msg` must be defined in
  the main module, because only the main module's own names are checked
  against what the platform wants.
- `import Platform.View as V` (from #294): the alias is not followed.
- Shadowing and names brought in with `exposing`: a local name of the same
  spelling silently wins or loses, depending on the order of a list.

There are three more things this ADR settles, because they belong to the
project model and were raised on #340:

- **Imports follow Roc, not Elm.** `import Platform.Element` makes the
  module available as `Element`, because Roc treats `Platform` as a package
  alias. Elm keeps the full name `Platform.Element` unless you write
  `as Element`. This surprised Eelco while editing crossload's `Theme.punk`.
- **`punk.toml` grows.** `[app] name` and `main`, `[packages] Json = "json"`
  and `clock = false` are written out even when they say nothing.
- **`capabilities.json` is noisy and in the wrong place.** It records every
  use with its line number, so any edit above a use changes it, and CI fails
  until it is regenerated. It sits in `src/`, among the files people and
  agents write, so it looks like something to edit.

## Options considered

1. **Keep patching per bug.** Each fix is small, but the cause stays: a
   lookup that fails is silent, and each new feature (aliases, re-exports, a
   language server) is a new place for the same mistake.
2. **One project model, with a resolver that runs before translation and
   fails closed** (chosen). It is the first stage of a front end of punk's
   own. The translator keeps its job but asks resolved symbols instead of
   strings. It is a medium-sized change that can land in steps.
3. **Write punk's own type checker now.** It would also catch the type
   errors that Roc reports today in Roc's terms. But it is large, it would
   block every other item for weeks, and it needs the resolver anyway.
   #355 explores it as a spike, in shadow, on top of option 2.

## Decision

### 1. One project model

A **project** is a folder with a `punk.toml`, as now. The project model is
built **once per command**, from `punk.toml` and the source tree. It holds:

- the manifest, with its defaults filled in (section 5);
- the platform and packages, with their interfaces;
- the module graph: the main module and every module it imports,
  transitively, plus the file a command was asked about. Cycles are an error
  (P707), as in Elm;
- per module, its imports, resolved (section 2), and its interface
  (section 3).

`check`, `build`, `test`, `review`, `fmt` (where it needs names), the
capabilities summary and a later language server all start from this model.
None of them builds a context of its own.

The main module is special **only** in what it must expose to the platform
(`main`, `Model`, `Msg`, `Settings`). It is not special in how its names
resolve. When the main module exposes a type it imported (`Model` from
`State`), that is the same type: the resolver follows the symbol, so the
type does not have to be defined in the main module (#343, part 2).

**Checking one file** (`punk check src/View.punk`, and the editor on save)
builds the model of the project the file is in, and reports the problems of
that file. This makes #342 a consequence of the model, not a special case.

**A single-file program** (an `app [main!] { ... }` header, no `punk.toml`)
is a project of one module. Its header gives the platform and packages that
`punk.toml` would. It uses the same model and the same resolver, so a script
and an app can't disagree on what a name means.

### 2. Resolution: a symbol for every reference

Resolution runs on the parsed module before translation. Every name in the
program gets a **symbol**:

| Field | Meaning |
| --- | --- |
| module | where the name is defined: this module, another module of the project, the platform, a package, or the built-ins |
| name | the name in punk's spelling |
| kind | value, function, type, type alias, tag, table, or module |
| arity | for a function, its number of arguments; for a tag, the number of values it carries |
| order | the boundary order: whether a call must move its arguments for Roc |

The translator's rewrites (argument order, zero-argument calls, tags as
functions, tags of other modules, tables) read the symbol of the name in
front of them. They no longer split strings or look in maps by text. When
the translator meets a name that has no symbol, that is a compiler bug, and
it stops with an internal error. It never writes the name out unchanged.

Scopes are explicit, and the rule for shadowing is this: a local binding (a
function argument, a `let`, a pattern in `case`, a lambda argument) may not
have the name of a top-level definition of its module, or of a name brought
in by `exposing`. Upstream Roc forbids shadowing a top-level name (#258), and
Elm reports it too. The resolver reports it as P709, with the place of both
bindings. This is the check that
[#273](https://github.com/eelcoh/punk/issues/273) asks for; it lands with the
resolver in step (b). Locals may shadow other locals in nested scopes only
where Roc allows it; the resolver follows Roc there, because Roc rejects
the rest anyway.

### 3. Module interfaces carry types

A module's interface lists what it exposes. For each value, the interface
has its **declared type** (every exposed name already has an annotation, by
rule P201). For each type, it has its tags **with the types of their
values**. For a table, it has its row type. The types are written in punk's
own type syntax tree (the one `type_text.zig` prints), not in Roc's.

This is what #343 needs: the arity of an imported tag. It is also what a
type checker needs. #355 can read the interfaces and the resolved modules
without going back to the source text or to Roc.

### 4. Imports follow Elm

Eelco decided this on 2026-12-22: when in doubt, follow Elm.

| You write | You use |
| --- | --- |
| `import Platform.Element` | `Platform.Element.text` |
| `import Platform.Element as Element` | `Element.text` |
| `import Platform.Element exposing (text, row)` | `text`, `row`, and `Platform.Element.column` |
| `import Json.Decode as D` | `D.string` |
| `import Catalog` (a module of the project) | `Catalog.entries` |

- An alias must not be the name of another import or of another module the
  program imports (P705). Two imports must not expose the same unqualified
  name, and an exposed name must not clash with a top-level name of the
  module (P704).
- **A deliberate deviation from Elm.** Elm reports an ambiguous unqualified
  name only where it is *used*. P704 reports the clash at the import, even
  when the name is never used. A name with two meanings in one module is a
  trap for an agent that reads one import and not the other, and the error
  at the import says where to fix it.
- **Migration.** The short name without `as` (`import Platform.Element`,
  then `Element.text`) gets a **warning**, P602, with a fix that adds
  `as Element` to the import. `punk check --json` offers the fix per
  import. Applying it to a whole project needs a new command, `punk fix`: it
  runs the check on every module of the project and applies every fix that
  `punk check --json` marks as machine-applicable, then formats the changed
  files. It is part of follow-up 1, and it is useful beyond this migration. This is in the release that
  ships step (b). In the release after it, the short name without `as` is an
  error. The resolver can tell the two forms apart without guessing, so the
  fix is mechanical. The templates, examples, tutorial, skills, `llms.txt`
  and the README samples (checked by `test/readme.sh`, which will fail until
  they change) switch to the Elm form in the same PR as the warning.

### 5. Fail closed: name errors have their own codes

The new **P7xx** range is for name resolution. Each code is an error and
points at the exact place.

| Code | Rule |
| --- | --- |
| P701 | an import names a module that exists: in the project, the platform, a package, or the built-ins |
| P702 | a qualified name (`Catalog.entries`) is defined in the module it names |
| P703 | a qualified name, or a name in `exposing`, is exposed by its module (today's "does not expose" message, now with a code) |
| P704 | an unqualified name has exactly one meaning: no two imports expose it, and no import exposes a name the module defines itself |
| P705 | an import's alias does not hide another import or a module of the program |
| P706 | a module of the program is inside the project: in the folder of the main module or below it |
| P707 | the imports have no cycle |
| P708 | a name that is not qualified is defined: locally, at the top level, by an `exposing`, or as a built-in |
| P709 | a local binding does not shadow a top-level name or a name brought in by `exposing` ([#273](https://github.com/eelcoh/punk/issues/273)) |
| P710 | a name the program binds does not start with `punk_`, the prefix of the names the compiler makes up ([#634](https://github.com/eelcoh/punk/issues/634)) |

P602 is the warning from section 4 (P6xx are warnings, see
`src/punk/rules.zig`).

Today many of these mistakes reach Roc and come back as Roc type errors. A
punk error with a code, a place and (where possible) a fix replaces them.

### 6. A smaller `punk.toml`

The manifest gets shorter through defaults. Nothing about the security model
changes.

1. `[app] main` defaults to `src/Main.punk`, and `name` defaults to the
   folder's name.
2. Packages that come with punk (`json` today) need no `[packages]` entry.
   `import Json.Decode as D` finds it. Only other packages are listed. A
   listed package with the same name as a bundled one is the one used, so
   pinning a version stays possible. Because that swaps code the app runs,
   `.punk/capabilities.json` records for every package what it resolved to:
   `bundled` (with the punk version), or the URL and hash. A swap of `json`
   then shows in the same diff a reviewer reads for rights (section 7).
3. `[capabilities]` lists only what is on. A capability that is not
   mentioned is denied, exactly as `false` is today. So the default is still
   closed. `clock = false` and `files = "none"` remain valid, so no existing
   file breaks. `punk new` writes the short form.

The counter's manifest goes from ten lines to:

```toml
[app]
platform = "tui"

[capabilities]
clock = true
```

### 7. `capabilities.json`: in `.punk/`, without line numbers

- **Place.** `punk check --schema` writes `.punk/capabilities.json`. `.punk/`
  is where the project's machinery lives (ADR 0015); the host crate there
  reads the manifest at build time. The file stays **committed**, because
  its diff is the review of a change in the app's rights. Its content stays
  the same shape (ADR 0004).
- **Content.** Uses are listed per capability by **module**, without line
  numbers: `"clock": ["Main", "Ticker"]`. The file then changes only when the
  rights change, or when a module starts or stops using one. The module list
  helps a reviewer and fits the module graph.
- **Exact places on demand.** `punk check --uses` (and `--json`) prints
  file, line and column per use, from the project model. P501 and the other
  diagnostics keep pointing at the exact line, because they come from the
  check and not from the file.
- **Staleness.** The CI check and the build compare the rights, the module
  lists and the query IR. A moved line no longer makes the file stale.
- **Migration.** The next `punk check --schema` writes the new file and
  deletes `src/capabilities.json`. For one release the hosts' `build.rs`
  still reads the old place when the new one is missing, with a build
  warning. When both exist, the build fails, so that nobody reviews the wrong
  file. In that release `punk check` (without `--schema`) does the same: it
  reads the old file when the new one is missing and reports a P6xx warning
  that says to run `punk check --schema`; with both files present it is an
  error. The CHANGELOG says this under Breaking changes. The templates,
  `tools/new/`, the skills, `llms.txt` and the examples move in the same PR.
- `schema.sql` stays where it is. It is written by people during migrations
  (ADR 0017), so it is not purely generated.

### 8. Where the code lives

- `src/punk/project.zig` (the model) and a new `src/punk/resolve.zig` (the
  resolver and the symbols). Neither knows Roc. As in the rest of
  `src/punk/`, only `src/punk/roc/` may know Roc's compiler.
- The boundary order is a property of where a symbol comes from (a Roc
  module or platform vs a punk module). The resolver records it; the
  translator applies it.
- Resolution is the first stage of punk's own front end, in the same line as
  the query IR (ADR 0024): punk keeps its own typed description of the
  program, and Roc remains the backend (ADR 0021).

### 9. Steps

Each step lands on its own and keeps every test green.

- **(a) One context path.** Done in #339/#344.
- **(b) The resolver and the P-codes, in front of the existing rewrites.**
  It runs on every module and reports P701–P709 and the P602 warning. The
  translator still uses its string lookups. In this step the two are
  compared in tests: any name where they disagree is a bug in one of them.
  #342 (check one file through its project) and the interface types of
  section 3 land here. The import migration (section 4) ships with it.
- **(c) The rewrites use symbols.** The translator reads the resolver's
  symbols. #343 lands here (tags as functions, `Model`/`Msg` from another
  module). The manifest defaults (section 6) and the `capabilities.json`
  move (section 7) are separate PRs, in this step or after it.
- **(d) The string lookups are removed**, and the short-import warning
  becomes an error.

**Conformance check (with step b).** A CI script re-checks every example and
tutorial project twice more:
- once with the main module split, so that everything except what the
  platform wants moves to a sibling module that the main module imports;
- once with every import given an explicit alias.

The result of `punk check`, and of `punk test` where the project has tests,
must be the same as for the original. This is the test that would have
caught #339, #342 and #343 before a user did.

## Consequences

- A wrong name is a punk error with a code and a place, not a Roc type error
  about generated code. Agents get a fix they can apply (`punk check --json`).
- `check`, `build`, `test`, the editor and a future language server agree on
  what every name means, because there is only one resolver.
- The import change is breaking for existing apps, crossload included. It is
  mechanical: a warning with a fix in one release, an error in the next.
- `capabilities.json` moves and loses its line numbers, so the diffs get
  small. Existing projects migrate with one `punk check --schema`.
- Interfaces with types make #355 possible without going through Roc.
- Cost: a resolver of a few thousand lines of Zig, and for a while (step b)
  two ways of finding names, kept in step by tests.

## Follow-ups

Issues to create when this ADR is accepted:

1. Step (b): `resolve.zig`, P701–P709 (closes #273), P602 and a new
   `punk fix` command (applies every machine-applicable fix of the project),
   interface types, `punk check <file>` through its project (closes #342),
   the conformance check, and the docs, examples and skills in the Elm import
   form.
2. Step (c): the rewrites on symbols (closes #343).
3. `punk.toml` defaults (section 6).
4. `.punk/capabilities.json` without line numbers, and `punk check --uses`
   (section 7).
5. Step (d): remove the string lookups; P602 becomes an error.
