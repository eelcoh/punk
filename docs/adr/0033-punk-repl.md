# ADR 0033: `punk repl`, a Native Runner for Pure punk Expressions

- **Status**: Accepted (2026-12-26)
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
   definitions (`name = expr`, `f x = ...`, with an optional annotation)
   and `type` / `type alias` declarations. Builtins, Elm helpers, the
   bundled packages and, inside a project, its own modules can be
   imported. A `!` function is refused at the call with a punk diagnostic.
   Effects (cli platform, capabilities from `punk.toml`) are a later
   decision, the same one as for notebooks in ADR 0008.
2. **One session: one module in definition order.** The REPL keeps the
   punk source of the session's declarations as one virtual module, and
   each new entry is checked against it, the same rule as a document that
   shares a session between blocks (ADR 0008). Redefining a name replaces
   the earlier declaration in place, so the shadowing rule (P709) does not
   apply across entries. After a redefinition the session re-checks every
   later declaration, as `:reload` does: `g = f 1`, defined after `f`, gets
   the new `f`, and a declaration that no longer checks is reported and
   dropped from the session, with its name, so it can be entered again.
   No value is kept from an earlier version of the session.
3. **Multi-line input.** punk is indentation-based, so an entry can span
   lines (an annotation and its definition, a `case`, a block). An entry
   goes on while the parser reports an incomplete construct or the next
   line is indented, with a continuation prompt (`|`). A blank line ends
   it; so does a complete construct followed by a line at column one.
   Pasting a whole definition from a file works the same way.
4. **Punk in, punk out.** Input goes through the same translator, resolver
   and rules as `punk check`, so the errors are the same P-codes with the
   same text. Locations point into the entry (`repl:2:5` for its second
   line), not into translated Roc.
5. **Where the type and the value come from.** The type is the one Roc's
   session infers for the translated entry. The shadow checker of ADR 0021
   is not authoritative, so it isn't used here. A fixed table in the
   printer maps Roc's names back to punk's: `I64` → `Int`, `F64` →
   `Float`, `Str`, `List`, `Dict` and `Set` as punk names them, records
   with `:`, and nominal and tag types back to the punk declaration they
   were translated from (`Maybe`, `Result`, the app's own types). A type the
   table can't map is printed as `?` followed by a note that names it, never
   as raw Roc syntax. The value printer walks the Roc value guided by that
   punk type: `Just 1 : Maybe Int`, `{ name = "a", n = 2 }`,
   `[ 1, 2, 3 ]`. `:type` prints the same type without evaluating. A value
   of an opaque type is printed as its type name in angle brackets
   (`<Element msg>`), and a function as `<function>`.
6. **Commands.** `:type <expr>` (also `:t`), `:reload` (re-read the
   project's modules and re-check the session, as in point 2), `:reset`,
   `:quit` (also `:q`). Ctrl-C interrupts a running evaluation and keeps
   the session.
7. **Project and platform modules.** Inside a directory with `punk.toml`,
   the project model of ADR 0029 resolves imports, with the same names,
   `as` and P602 as an app. Outside a project, only builtins and bundled
   packages are available. A platform module (`Platform.Element`,
   `Platform.Time`) can be imported for its pure functions. Its opaque
   values print as in point 5, and a call of one of its effects is refused
   as in point 1.
8. **The engine and its interrupt.** The engine runs in a child process:
   the compiler binary (`libexec/punk`) started in a REPL mode that reads
   one Roc entry at a time and answers with the value and its type in a
   machine-readable form (JSON lines), with Roc's diagnostics as data. That
   mode is the fork hook. It sits on Roc's existing REPL session, adds no
   evaluation code of its own, and stays as small as the existing punk
   hooks. `punk repl` sends each translated entry to it. On Ctrl-C or after
   five seconds it kills the child, starts a new one and replays the
   session's declarations. The session is punk source, so a replay is
   cheap, and the interpreter needs no cooperative interrupt flag. If the
   replay itself fails, the session is reset, and `punk repl` says so.
9. **Where the code lives.** The entry reader, the session source, the
   type table and the value printer are in `src/punk/` (they also serve the
   browser runner). Starting and talking to the engine is in
   `src/punk/roc/`, behind the runner interface, so the own backend of
   ADR 0021 can replace it later. Nothing goes upstream to roc-lang/roc.
10. **Limits.** A value that prints to more than 64 KiB is cut with a
    note. The REPL reads no files except the project's sources and the
    bundled packages, and writes none.

## Consequences

- People and agents get a quick loop without writing a file. The
  punk-check-loop skill and llms.txt can mention it for trying an
  expression.
- Values come from the interpreter. ADR 0008 already calls the compiler
  authoritative for punk semantics, and the interpreter a preview. A
  difference between `punk repl` and a built program is a bug, tracked
  like a translator bug.
- Known differences between the interpreter and a built program, so they
  aren't filed as REPL bugs: Roc's compile-time crash on some top-level
  constants with nested closures (#439) can also appear in a REPL entry;
  an unannotated number literal defaults to `Dec` in Roc's REPL (it prints
  `6.0` for `x + 1`), and the REPL shows that type as it is mapped, so an
  annotation (`x : Int`) gives integer arithmetic as in a program; and
  integer overflow follows the interpreter, which the implementation checks
  against compiled code and documents where it differs.
- The fork hook is one more thing to carry through upstream syncs. The
  sync check gets a REPL smoke test (one expression, one definition, one
  error) so a sync that breaks it is caught.

## Acceptance criteria for the implementation

- [ ] `punk repl` evaluates `List.map (fn x = x * 2) [ 1, 2, 3 ]` and prints
      `[ 2, 4, 6 ] : List Int` (or the type punk infers for it).
- [ ] A definition on one line can be used on the next; redefining `f`
      re-checks a later `g = f 1`, which then uses the new `f`.
- [ ] A multi-line `case`, and an annotation followed by its definition,
      can be typed or pasted.
- [ ] A value of a type the table can't map prints `?` with a note, never Roc syntax.
- [ ] In a project, `import Notes as N` works, and `:reload` picks up an edit.
- [ ] A type error gives the same diagnostic text as `punk check` for the same
      code, located in the line.
- [ ] A `!` function is refused with a punk diagnostic.
- [ ] Ctrl-C and the five-second limit interrupt a loop without ending the session.
- [ ] A test script drives `punk repl` over stdin in CI.
- [ ] llms.txt, the punk-check-loop skill, the CHANGELOG and the tutorial mention it.
