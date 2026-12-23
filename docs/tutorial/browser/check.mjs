import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cp, mkdtemp, readFile, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve, sep } from "node:path";
import { instantiateCounter } from "../../../platforms/browser/example/host.mjs";
import { createEvaluator } from "./evaluator.mjs";
import { notebookCells } from "./notebook-example.mjs";

const compiler = process.argv[2] ?? "punk";
const punk = compiler.includes(sep) ? resolve(compiler) : compiler;
const artifacts = new URL("../../../zig-out/browser/", import.meta.url);
const fixture = file => readFile(new URL(file, import.meta.url), "utf8");

// The encoder and value modules shipped in punk-lang v0.1.8.
const jsonDigests = {
  "Encode.punk": "b404a9822ac03d1661e63dc29ce1c3fd48435520bcc7a9813c8c1e9975abf83d",
  "Value.punk": "8ed99f19c3097459a96f13a0d272807a1458d2db19c27553e18f17a15b2b97ea",
};
for (const [file, digest] of Object.entries(jsonDigests)) {
  const bytes = await readFile(new URL(file, artifacts));
  assert.equal(createHash("sha256").update(bytes).digest("hex"), digest, `${file} must come from punk-lang v0.1.8`);
}

const started = performance.now();
const bytes = await Promise.all(["punk-translate.wasm", "repl.wasm"].map(file =>
  readFile(new URL(file, artifacts))
));
const [translator, repl] = await Promise.all(bytes.map(binary => WebAssembly.compile(binary)));
const compiled = performance.now();
const evaluate = createEvaluator(translator, repl);
const source = await fixture("JsonExample.punk");
const expected = (await fixture("JsonExample.out")).trimEnd();

function values(result) {
  assert.ok(result.values, JSON.stringify(result.diagnostic));
  return result.values;
}

function string(result) {
  return JSON.parse(values(result)[0]);
}

const first = performance.now();
assert.equal(string(evaluate(source)), expected);
const rerun = performance.now();
const editedJson = source.replace("Shopping", "Groceries");
assert.equal(string(evaluate(editedJson)), expected.replace("Shopping", "Groceries"));
const edited = performance.now();

const violation = evaluate(source.replace(/result =[^]*$/, 'result = crash "stop"\n'));
assert.equal(violation.diagnostic?.code, "P101");
assert.equal(violation.diagnostic?.line, 7);
assert.equal(violation.diagnostic?.col, 10);
assert.equal(string(evaluate(source)), expected);

const validation = await fixture("NotesValidation.punk");
const validationValue = string(evaluate(validation));
assert.deepEqual(JSON.parse(validationValue), { title: "Shopping", body: "milk, bread" });
const missingBody = validation.replace(',\\"body\\":\\"milk, bread\\"', "");
assert.notEqual(missingBody, validation);
const validationError = string(evaluate(missingBody));
assert.match(validationError, /field named `body`/);

const shoppingList = await fixture("ShoppingList.punk");
const stillToBuy = JSON.parse(values(evaluate(shoppingList))[0]);
const staticShopping = (await fixture("../src/first-notebook.md")).match(/<ul id="shopping-results"[^>]*>([^]*?)<\/ul>/);
assert.ok(staticShopping, "missing the static shopping result");
assert.deepEqual(stillToBuy, [...staticShopping[1].matchAll(/<li>([^<]+)<\/li>/g)].map(([, item]) => item));
const homepageShopping = (await fixture("../../site/index.html")).match(/class="preview-caption"[^>]*>[^<]*<code[^>]*>([^<]+)<\/code>/);
assert.ok(homepageShopping, "missing the homepage shopping result");
assert.deepEqual(JSON.parse(homepageShopping[1]), stillToBuy, "homepage shopping preview");

const boughtMilk = shoppingList.replace(/(^milkBought =\n    )False$/m, (_, prefix) => prefix + "True");
const remaining = JSON.parse(values(evaluate(boughtMilk))[0]);
assert.deepEqual(remaining, ["Apples"]);

const names = notebookCells.map(cell => cell.result);
const notebook = `module Example exposing (${names.join(", ")})\n\n` +
  notebookCells.map(cell => cell.source).join("\n\n");
const updatedNotebook = notebook.replace("21", "20");
assert.deepEqual(evaluate(notebook, names).values, ["21", "42"]);
assert.deepEqual(evaluate(updatedNotebook, names).values, ["20", "40"]);
assert.ok(evaluate(notebook.replace(/first =\s+21/, ""), names).diagnostic);
assert.ok(evaluate(notebook.replace(/first =\s+21/, "first = result"), names).diagnostic);
assert.deepEqual(evaluate(notebook, names).values, ["21", "42"]);

const counterArtifacts = new URL("../../../zig-out/browser-counter/", import.meta.url);
const counter = await instantiateCounter(await readFile(new URL("counter.wasm", counterArtifacts)));
const counts = [0, 1, 999];
const browserCounts = counts.map(count => Number(counter.update(BigInt(count))));
assert.deepEqual(browserCounts, [1, 2, 0]);

const work = await realpath(await mkdtemp(join(tmpdir(), "punk-browser-parity-")));
try {
  for (const file of Object.keys(jsonDigests)) {
    await cp(new URL(file, artifacts), join(work, file));
  }

  async function compileAndRun(module, expressions, imports = []) {
    await writeFile(join(work, "Example.punk"), module);
    await writeFile(join(work, "Main.punk"), [
      'app [main!] { Platform: platform "cli" }', "",
      "import Platform.Stdout as Stdout", "import Example", ...imports, "", "",
      "main! : List Str => {}", "main! _ =",
      ...expressions.map(expression => `    Stdout.line! (${expression})`), "",
    ].join("\n"));
    const executable = join(work, process.platform === "win32" ? "example.exe" : "example");
    execFileSync(punk, ["build", `--output=${executable}`, "Main.punk"], { cwd: work, timeout: 60_000 });
    return execFileSync(executable, { cwd: work, encoding: "utf8", timeout: 5_000 }).replace(/\r?\n$/, "");
  }

  for (const [name, module, preview] of [
    ["JSON", source, expected], ["edited JSON", editedJson, expected.replace("Shopping", "Groceries")],
    ["notes validation", validation, validationValue], ["missing note body", missingBody, validationError],
  ]) {
    assert.equal(await compileAndRun(module, ["Example.result"]), preview, name);
  }
  for (const [module, preview] of [[shoppingList, stillToBuy], [boughtMilk, remaining]]) {
    const native = await compileAndRun(module, ["E.encode 0 (E.list E.string Example.result)"], ["import Encode as E"]);
    assert.deepEqual(JSON.parse(native), preview, "shopping list");
  }
  for (const module of [notebook, updatedNotebook]) {
    const native = await compileAndRun(module, names.map(name => `String.fromInt Example.${name}`));
    assert.deepEqual(native.split(/\r?\n/), values(evaluate(module, names)), "notebook");
  }
  const counterSource = await fixture("../../../platforms/browser/example/Counter.punk");
  const counterModule = counterSource.replace(/^app .*$/m, "module Example exposing (update)");
  const nativeCounts = await compileAndRun(counterModule, counts.map(count => `U64.toStr (Example.update ${count})`));
  assert.deepEqual(nativeCounts.split(/\r?\n/).map(Number), browserCounts, "counter");

  // Use Roc for this fixture because Punk reserves explicit crashes for tests.
  await cp(new URL("platform/", counterArtifacts), join(work, "platform"), { recursive: true });
  await writeFile(join(work, "Crash.roc"), `app [update] { pf: platform "./platform/main.roc" }

update : U64 -> U64
update = |count| {
    if count == 0 {
        crash "The browser app stopped."
    } else {
        count
    }
}
`);
  execFileSync(punk, ["build", "--target=wasm32", "--output=crash.wasm", "Crash.roc"], { cwd: work, timeout: 60_000 });
  const crashing = await instantiateCounter(await readFile(join(work, "crash.wasm")));
  assert.equal(crashing.update(1n), 1n);
  assert.throws(() => crashing.update(0n), { message: "The browser app stopped." });
} finally {
  await rm(work, { recursive: true, force: true });
}

console.log("Browser examples match the compiled Punk results.");
console.log(`Engine sizes: ${bytes.map(binary => binary.length).join(" + ")} bytes`);
console.log(`Compile: ${Math.round(compiled - started)} ms, first run: ${Math.round(rerun - first)} ms, edited run: ${Math.round(edited - rerun)} ms`);
