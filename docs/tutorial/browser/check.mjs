import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createEvaluator } from "./evaluator.mjs";

const started = performance.now();
const binaries = ["punk-translate.wasm", "repl.wasm"].map(file =>
  readFile(new URL(`../../../zig-out/browser/${file}`, import.meta.url))
);
const bytes = await Promise.all(binaries);
const [translator, repl] = await Promise.all(bytes.map(binary => WebAssembly.compile(binary)));
const compiled = performance.now();
const evaluate = createEvaluator(translator, repl);
const source = await readFile(new URL("JsonExample.punk", import.meta.url), "utf8");
const expected = (await readFile(new URL("JsonExample.out", import.meta.url), "utf8")).trim();

function value(result) {
  assert.ok(result.values, JSON.stringify(result.diagnostic));
  return JSON.parse(result.values[0]);
}

const first = performance.now();
assert.equal(value(evaluate(source)), expected);
const rerun = performance.now();
assert.equal(value(evaluate(source.replace("Shopping", "Groceries"))), expected.replace("Shopping", "Groceries"));
const edited = performance.now();
const violation = evaluate(source.replace(/result =[^]*$/, 'result = crash "stop"\n'));
assert.equal(violation.diagnostic?.code, "P101");
assert.equal(violation.diagnostic?.line, 7);
assert.equal(violation.diagnostic?.col, 10);
assert.equal(value(evaluate(source)), expected);

const validation = await readFile(new URL("NotesValidation.punk", import.meta.url), "utf8");
assert.deepEqual(JSON.parse(value(evaluate(validation))), { title: "Shopping", body: "milk, bread" });
const missingBody = validation.replace(',\\"body\\":\\"milk, bread\\"', "");
assert.notEqual(missingBody, validation);
assert.match(value(evaluate(missingBody)), /field named `body`/);

const shoppingList = await readFile(new URL("ShoppingList.punk", import.meta.url), "utf8");
assert.deepEqual(JSON.parse(evaluate(shoppingList).values[0]), ["Milk", "Apples"]);
const boughtMilk = shoppingList.replace(/(^milkBought =\n    )False$/m, (_, prefix) => prefix + "True");
assert.deepEqual(JSON.parse(evaluate(boughtMilk).values[0]), ["Apples"]);

const notebook = `module Example exposing (first, result)

first : Int
first = 21

result : Int
result = first * 2
`;
assert.deepEqual(evaluate(notebook, ["first", "result"]).values, ["21", "42"]);
assert.deepEqual(evaluate(notebook.replace("21", "20"), ["first", "result"]).values, ["20", "40"]);
assert.ok(evaluate(notebook.replace("first = 21", ""), ["first", "result"]).diagnostic);
assert.ok(evaluate(notebook.replace("first = 21", "first = result"), ["first", "result"]).diagnostic);
assert.deepEqual(evaluate(notebook, ["first", "result"]).values, ["21", "42"]);

const counter = await WebAssembly.instantiate(
  await readFile(new URL("../../../zig-out/browser-counter/counter.wasm", import.meta.url)),
);
assert.equal(counter.instance.exports.update(0n), 1n);
assert.equal(counter.instance.exports.update(1n), 2n);
assert.equal(counter.instance.exports.update(999n), 0n);

console.log(`Engine sizes: ${bytes.map(binary => binary.length).join(" + ")} bytes`);
console.log(`Compile: ${Math.round(compiled - started)} ms, first run: ${Math.round(rerun - first)} ms, edited run: ${Math.round(edited - rerun)} ms`);
