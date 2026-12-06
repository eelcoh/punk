# Reactive notebooks for punk-lang

Deliver one tutorial notebook that people can read, change, and share. Keep
the editor flat and document-oriented, with syntax-coloured code, results
next to their source, and controls close to the selected cell. Use the
existing browser Wasm runner and measure interactive performance locally.
[Roclet demos](https://ageron.github.io/roclet/)

Editable examples and the notebook moved forward as onboarding work so that
readers can try the language in the tutorial. Browser applications have a
separate platform track in [ADR 0007](adr/0007-browser-webassembly.md). The
notebook's dependency model uses the runner interface from
[ADR 0008](adr/0008-editable-examples.md) and compiler-resolved symbols that
can be supplied by the successor front end.

Today the prototype shares a Punk module across code cells, displays named
results, and runs either the whole notebook or a prefix. It can rebuild after
an edit. The next milestone gives cells stable identities and makes their
dependencies independent of display order.
[Notebook prototype](tutorial/src/notebook.md) ·
[Editable examples ADR](adr/0008-editable-examples.md)

## 1. Publish one reactive tutorial

Use a small report that a reader can change, such as a community seed order.
Put the order total above its input quantities and prices. Place Markdown
explanations between the code cells. Show the total inline and give the reader
an `expect` check they can make fail and fix.

| Work | Done when |
|---|---|
| Document model | A single checked-in fixture stores Markdown and code cells with stable IDs. Readers can move a cell without changing its meaning. Markdown renders with scripts disabled, and user-authored Markdown cannot execute HTML or scripts. |
| Inline evaluation | A code cell can end in an expression and display its value and type without a separate result-name field. A definition-only cell needs no output. Errors and test results appear at the cell that owns them. |
| Dependencies | Resolve references through the compiler, including imports and local shadowing. Use the resolved symbols to map dependencies across cell IDs. Report duplicate definitions and unsupported cycles at the responsible cells. |
| Reactive updates | Changes invalidate dependent results. The total updates when the reader edits an input below it. Moving the input keeps the total and checks unchanged. Removing or breaking the input clears affected results, and fixing it recovers without a page reload. Independent results remain visible. |
| Publication | The homepage links directly to the tutorial. The initial explanation and a CI-checked result are readable before the engine loads. The same fixture drives the static page and the editable session. |

Decide how the runner receives cells, returns cell-scoped source ranges, and
discards results from superseded runs before changing the editor. Prototype
compiler-derived dependencies using a forward reference, a shadowed name, a
deleted binding, and a cycle. The first implementation can recheck the full
module after edits while evaluating only invalidated outputs. Benchmark
startup and input-to-result time locally and record the cost of each phase.

For the release check, open the published tutorial in Chromium, edit and move
an input below and above its consumer, break and repair a live check, and
cancel a run while editing again. Compare the resulting values with a clean
run from the same fixture.

## 2. Make notebooks reusable in docs and portable

Extract the tutorial's document and runner integration for package “Try it
out” blocks and other docs. Keep an individual example isolated by default.
Allow a document to share a session explicitly when its examples build on
one another. Add local drafts and a portable source export that includes the
cell structure and pins the compiler and dependencies.

Done when a reader can open a published package example, edit and save a
copy, reload it, and export and reopen it in a fresh browser session with the
same visible cells and results. The static page still shows its checked
output without scripting.
[Package docs #129](https://github.com/eelcoh/punk/issues/129) ·
[Playground #121](https://github.com/eelcoh/punk/issues/121)

## 3. Add richer outputs and inputs through examples

Build the first table with a small report and the first widget with one
editable parameter. Use typed display values and treat widget values as
inputs in the same dependency graph. Add attachments when a report needs
local data, with reproducible file references and a way to include the data
in an export.

Done when changing one input redraws its dependent result, replacing a
document attachment reruns the affected report, and both examples can be
shared and reproduced. Use the browser platform capability model for any
effect beyond evaluating pure Punk code.
[Reactive notebook #120](https://github.com/eelcoh/punk/issues/120) ·
[Browser platform ADR](adr/0007-browser-webassembly.md)
