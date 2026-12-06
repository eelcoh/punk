#!/bin/sh
# Stage the editable examples and browser counter into the rendered tutorial.
set -eu

book=${1:-docs/tutorial/book}
mkdir -p "$book/browser" "$book/browser-counter"
for file in JsonExample.punk NotesValidation.punk ShoppingList.punk notebook-example.mjs shopping-list.mjs editor.mjs evaluator.mjs runner.mjs worker.mjs; do
    cp "docs/tutorial/browser/$file" "$book/browser/"
done
for module in punk-translate repl; do
    gzip -n -c "zig-out/browser/$module.wasm" > "$book/browser/$module.wasm.gz"
done
cp zig-out/browser-counter/index.html zig-out/browser-counter/counter.mjs zig-out/browser-counter/host.mjs \
    zig-out/browser-counter/counter.wasm "$book/browser-counter/"
