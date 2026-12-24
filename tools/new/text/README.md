# @app@

A text module in [punk-lang](https://github.com/eelcoh/punk): one pure
function, `run : Str -> Str`, built as WebAssembly for Node, a VS Code
extension or a web page.

```
punk build                    # build/@app@.wasm, build/@app@.mjs, build/@app@.cjs
punk test                     # run its expect tests
punk fmt src/Main.punk        # format it
punk check src/Main.punk      # check it
```

Call it from JavaScript through the loader next to the `.wasm`:

```js
import { readFile } from "node:fs/promises";
import { load } from "./build/@app@.mjs";

const app = await load(await readFile("build/@app@.wasm"));
console.log(app.run("Ada")); // Hello, Ada!
```

In CommonJS (a VS Code extension): `const { load } = require("./build/@app@.cjs")`.

`run` is pure: no files, network, clock or randomness. Structured input
and output go through the `json` package, as JSON text. An error the app
expects (bad input) belongs in its output; a crash (an integer overflow,
out of memory) throws a `PunkError`, and the next call starts fresh.

For a command-line tool with the same logic, put it in a module of its own
and call it from a `cli` app (`punk new cli`).

`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.
