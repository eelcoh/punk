# ADR 0033: `punk repl`, a Native Runner for Pure punk Expressions

- **Status**: Proposed
- **Context**: [#142](https://github.com/eelcoh/punk/issues/142) (tooling, goal G)
- **Related**: [ADR 0008](0008-editable-examples.md) (the runner interface for docs, playground and notebooks), [ADR 0021](0021-keep-roc-as-backend.md) (Roc stays the backend), [ADR 0029](0029-project-model-and-name-resolution.md) (one project model, resolved names)

## Context

A REPL helps people learn punk and lets an agent or a person try an
expression quickly. #142 asks for `punk repl`: an expression and its value
and type in punk syntax, definitions that stay for the next line, the
modules of the current project, and the same diagnostics as `punk check`.

There are two Roc REPLs in the pinned compiler:

- **`roc repl`** in the native CLI (`src/cli/ReplSession.zig` in the fork).
  It works in the compiler that punk ships (`libexec/punk repl`). It keeps
  definitions across lines, has `:t <name>` and `:defs`, and reports
  errors with Roc's reporting. It evaluates with the interpreter, so a line
  answers in well under a second. It reads Roc, not punk, and prints Roc
  values and types (`Ok("a")`, `{ n: 2.0, name: "a" }`).
- **`repl.wasm`**, the same session built for the browser. ADR 0008 already
  uses it, through a punk runner interface, for editable examples and the
  notebook.

ADR 0008 makes the runner interface the stable API and the Roc REPL a
replaceable implementation. It accepts punk source and pinned package
inputs, returns typed values or diagnostics in punk source coordinates,
and supports reset and interrupt.

## Options considered

- **A. A native runner over Roc's REPL session.** `punk repl` translates
  each line to Roc with the punk translator, gives it to the REPL session
  in-process, and prints the result in punk syntax. It is fast and has no
  extra dependencies. It needs a small hook in the fork's REPL session,
  next to the hooks punk already has.
- **B. Run `repl.wasm` under Node.** This reuses the browser runner
  exactly, but makes Node a dependency of a terminal tool and adds the
  Wasm engine's startup to each session.
- **C. Compile each line as a small program.** This uses the production
  path and gives exact semantics, but costs seconds per line and needs
  session state across builds.

## Decision

**A.** `punk repl` is a native implementation of the ADR 0008 runner
interface. The browser keeps `repl.wasm`, and both run the same punk
steps: translation, design rules and value printing. Only the engine under
them differs.

1. **Scope of the first version: pure code only.** Expressions,
   definitions (`name = expr`, `f x = ...`, with an optional annotation on
   the line before) and `type` / `type alias` declarations. Builtins, Elm
   helpers, the bundled packages and, inside a project, its own modules can
   be imported. A `!` function is refused with a punk diagnostic. Effects
   (cli platform, capabilities from `punk.toml`) are a later decision, the
   same one as for notebooks in ADR 0008.
2. **One session, as the notebook has.** The REPL keeps the punk source of
   the definitions so far as one virtual module, and each new line is
   checked against it. This is the same rule as a document that shares a
   session between blocks (ADR 0008). Redefining a name replaces the
   earlier definition: the REPL is not a module, so the shadowing rule
   (P709) does not apply across lines.
3. **Punk in, punk out.** Input goes through the same translator, resolver
   and rules as `punk check`, so the errors are the same P-codes with the
   same text. Locations point into the line (`repl:1:5`), not into
   translated Roc. Values are printed in punk syntax (`Just 1`,
   `{ name = "a", n = 2 }`, `[ 1, 2, 3 ]`), and every result line has its type
   in punk names (`: List Int`). Printing is driven by the punk type, so a
   Roc-only shape such as `Ok("a")` never reaches the user.
4. **Commands.** `:type <expr>` (also `:t`), `:reload` (re-read the
   project's modules and replay the session's definitions, reporting any
   that no longer check), `:reset`, `:quit` (also `:q`). Ctrl-C interrupts a
   running evaluation and keeps the session.
5. **Project modules.** Inside a directory with `punk.toml`, the project
   model of ADR 0029 resolves imports, with the same names, `as` and P602 as
   an app. Outside a project, only builtins and bundled packages are
   available.
6. **Where the code lives.** The line protocol, the session source and the
   value printer are in `src/punk/` (they also serve the browser runner).
   Everything that touches Roc's REPL session is in `src/punk/roc/`,
   behind the runner interface, so the own backend of ADR 0021 can replace
   it later. The fork gets only the hook that the session needs, kept as
   small as the existing punk hooks. Nothing goes upstream to roc-lang/roc.
7. **Limits.** Each evaluation runs with the same time limit as the
   browser runner (five seconds, then interrupt), and a value that prints
   to more than 64 KiB is cut with a note. The REPL reads no files except
   the project's sources and writes none.

## Consequences

- People and agents get a quick loop without writing a file. The
  punk-check-loop skill and llms.txt can mention it for trying an
  expression.
- Values come from the interpreter. ADR 0008 already calls the compiler
  authoritative for punk semantics, and the interpreter a preview. A
  difference between `punk repl` and a built program is a bug, tracked
  like a translator bug.
- Number literals follow what the translated code says. Where punk and Roc
  default differently (Roc's REPL prints `6.0` for `x + 1`), the punk
  translator's defaulting decides, and the printer shows the punk type.
- The fork hook is one more thing to carry through upstream syncs. The
  sync check gets a REPL smoke test (one expression, one definition, one
  error) so a sync that breaks it is caught.

## Acceptance criteria for the implementation

- [ ] `punk repl` evaluates `List.map (fn x = x * 2) [ 1, 2, 3 ]` and prints
      `[ 2, 4, 6 ] : List Int` (or the type punk infers for it).
- [ ] A definition on one line can be used on the next; redefining replaces it.
- [ ] In a project, `import Notes as N` works, and `:reload` picks up an edit.
- [ ] A type error gives the same diagnostic text as `punk check` for the same
      code, located in the line.
- [ ] A `!` function is refused with a punk diagnostic.
- [ ] Ctrl-C and the five-second limit interrupt a loop without ending the session.
- [ ] A test script drives `punk repl` over stdin in CI.
- [ ] llms.txt, the CHANGELOG and the tutorial mention it.
