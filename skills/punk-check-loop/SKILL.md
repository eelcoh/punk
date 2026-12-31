---
name: punk-check-loop
description: Use whenever you write or change a .punk file. The loop that gets punk code to compile, punk fmt then punk check --json and fixing the first problem, plus what the common error codes usually mean.
---

# The punk check loop

punk's promise is "if it compiles, it runs", so most of the work is getting
the compiler to agree. Work in this loop, and don't run the app before the
loop is clean.

1. Write or change the file.
2. `punk fmt File.punk`. The formatter decides the layout, so don't fight
   it. If it says it left the file alone, the file has a syntax error: go to
   step 3.
3. `punk check --json File.punk`. It writes one JSON document on stdout:
   `errors`, `warnings` and `problems`, and each problem has a `code`, a
   1-based `line`/`column` in the `.punk` file and a `message`. Exit code 1
   means errors. `arithmetic` in it is a report of arithmetic that can trap,
   not a list of problems.
4. Fix **the first problem only**, then go back to step 2. Later problems are
   often caused by earlier ones. punk lists the errors of every top-level
   definition, so problems in other definitions are usually independent:
   you may fix several of those in one pass. A problem whose `fix` has
   `"machineApplicable": true` can be fixed with `punk fix` (all such fixes
   of the app at once). After an upgrade of punk, `punk fix --check` fails
   while anything of an older release is left.
5. When there are no errors and no warnings (a warning also fails a build),
   run `punk test File.punk` for `expect`s. For a terminal app, run
   `punk test` from the project directory for its simulation tests. For a
   server app, `punk test` runs `expect!` and simulations through its host.

To try a small expression before putting it in a file (what does
`String.split "," "a,b"` give, which type has this helper?), use
`punk repl`: it prints the value and its type, keeps definitions between
entries, and reports the same errors as `punk check`. Inside a project it
can `import` the project's modules (`:reload` after you edit one). It runs
pure code only, and an unannotated number is `Dec` there.

## Readability pass

Before handing off a change, read the changed code using **Style** in
`llms.txt`.

- Check that related types and operations are easy to find, and that each
  module exposes the functions its callers need.
- Follow the successful path through the function. Give meaningful steps
  names, and use `case` where the branches make different decisions.
- Check that effects are visible in the handler or named `!` helpers. Keep
  decisions pure where possible and keep transaction boundaries visible.
- For style-only changes, check the existing tests for wire responses,
  error mapping and effect order.

## What the codes usually mean

| Code | Usual cause | Usual fix |
|---|---|---|
| `P001` | Syntax: Roc or Elm habits such as `f(a, b)`, `\x ->`, `let ... in`, tabs, `{ }` bodies | punk syntax: `f a b`, `fn x =`, a block of `name = value` lines, 4 spaces |
| `P101` / `P102` | `crash` / `dbg` outside an `expect` | return a `Result` or `Maybe` with your own error tag |
| `P103` | imports a `.roc` file next to the program | write the module in punk (`.punk`), or use it as a package (`[packages]` in punk.toml, or the app header) |
| `P106` | module defines `isEq` or `toHash` | equality and hashing are structural: keep the constructor private and normalize in a constructor function |
| `P107` | arithmetic that can fail in a module that `punk.toml` makes strict | the checked function the message names (`a \|> Int.checkedAdd b`), and return or match its `Result`; don't hide the error with `Result.withDefault 0`, and don't loosen `[arithmetic]` |
| `P201` | an exposed function of a module has no annotation | add `name : Type` above it |
| `P301` | SQL built with `${}` or `++` | a literal with `$1`, values as `Sql.text x` parameters |
| `P302` | Mongo collection or field name is not a literal, or starts with `$` | pass a plain string literal (no `$` operators) |
| `P303` | `Sql.query` names an unknown table/column or wrong parameter type, or changes settings/the role (`SET`, `set_config`, `punk.user_id`) | match the module's `table` declarations and column types |
| `P401` | a `table` misses a policy line or its key isn't a column | all four of `read`, `insert`, `update`, `delete` |
| `P402` | a query uses a function the database can't run | compute the value before the query, pass it in |
| `P403` | a column that isn't there, or a wrong type (also: sorting on `Bool`) | check the row type of the `table` |
| `P404` | a query the policy forbids, or `Db.runAs!` where no policy looks at the user | change the policy, or use `Db.run!` |
| `P405` | the tables differ from `schema.sql` | see the skill `punk-migration` |
| `P501` | the code does what `punk.toml` doesn't allow | don't widen `punk.toml` yourself: say which line the feature needs, for review |
| `P502` | `punk.toml` can't be read, or the app it names has an `app` header, or a library's `main.roc` differs from its `[package]` | fix `punk.toml`; the app is a module (`module Notes exposing (Settings, main)`); for a library run `punk check --schema punk.toml` |
| `P504` | A Postgres query's IR is missing from `.punk/capabilities.json` | Run `punk check --schema` on the app's entry file after changing a query |
| `P507` | an explicit route collides with a host probe | rename the route or change `[server] liveness` / `readiness` in `punk.toml`; regenerate with `punk check --schema` and rebuild |
| `P508` | app code calls an internal platform building block (`Cmd.fetch`, `Cmd.ask`, `Cmd.zone`, `Cmd.page`, `Cmd.work`, `Sub.every`, `Sub.onFragment`, `Sub.onResize`, `Mongo.runFind!`) directly | call the wrapping module named in the error (`Http`, `Storage`, `Time.here`, `Nav`, `Viewport`, `Command`, `Clock.every`, `Mongo.all!`/`first!`) |
| `P505` | `capabilities.json` in both places, `.punk/` and next to the app | delete the old one next to the app |
| `P801` - `P806` | the workspace: its members, release, packages and records | see the skill `punk-workspace` |
| `P602` | an import called by its last part (`Element.text`) without `as` | `import Platform.Element as Element`; `punk fix` adds every missing `as` |
| `P603` (warning) | `capabilities.json` is in its old place next to the app | run `punk check --schema`: it moves the file to `.punk/capabilities.json` |
| `P701` / `P702` / `P703` | an import of a module that isn't there, or a name its module doesn't define or expose | check the spelling and folder (`Api.Price` is `Api/Price.punk` in the main module's folder, whichever module imports it); add the name to that module's `exposing` (`Shape(..)` for tags) |
| `P704` / `P709` | an exposed name that has two meanings, or a local name that hides a top-level or exposed one | qualify the imported name instead of exposing it; rename the local name (the `P709` fix does it) |
| `P705` / `P707` | two imports with the same alias, an import with the last name of the module itself, or modules that import each other in a circle | give one import its own `as`; move what both modules need into a third |
| `P708` | a name that isn't defined anywhere in scope: often a typo, or a function of another module without the module in front | take the fix when there is one (a close name is a guess: check it); else write `Module.name` or add it to the import's `exposing` |
| `P710` | a name you define starts with `punk_`, which is reserved for the compiler | rename it (record fields may keep such a name) |
| `roc/type-mismatch` | the types don't agree; the message shows both in punk syntax | read the expected type; often an argument order (value last, as in Elm) |
| `roc/not-equatable` / `roc/not-comparable` / `roc/not-a-number` | a type variable lacks a constraint, or a type has no order/equality | write `equatable`, `comparable`, or `number` in the annotation; for a custom type's order expose `compare : T -> T -> Order`; for `Str` use `String.compare` |
| `roc/name-not-in-scope` | a typo, a missing `import`, or a Roc name (`keep_if`) instead of punk's (`List.filter`) | use the names in `llms.txt` |
| `undefined symbol: roc_*` (link error) | `.punk/host` (or a pinned `punk-server` / `punk-tui` crate) is older than the compiler and lacks a hosted function | upgrade `.punk/host` from a fresh `punk new` app (keeping local edits such as `SETTINGS`), or bump the pinned host crate |

## Don't

- Don't silence a problem. That includes `crash`, `_ = ...` to drop a
  `Result`, and a catch-all `_ ->` branch that hides a case you should handle.
- Don't edit generated files (`schema.sql`, `llms.txt`).
- Don't add loops. There are none: use `List.*`, `fold`, or recursion.
