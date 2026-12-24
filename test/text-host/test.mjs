// Edge cases of the text platform's host, run by test/text-module.sh after
// `punk build` in this folder.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { load, PunkError } from "./build/edges.mjs";

const bytes = await readFile("build/edges.wasm");

// An answer that is a seamless slice of the input: trimming a long input
// gives a string that points into the input's allocation. Checked on the
// raw exports, so the test sees the pointers.
{
  const { instance } = await WebAssembly.instantiate(bytes, { env: { punk_error() {} } });
  const x = instance.exports;
  const input = new TextEncoder().encode("   " + "x".repeat(1 << 20) + "   ");
  const at = x.punk_input(input.length);
  new Uint8Array(x.memory.buffer, at, input.length).set(input);
  const out = x.punk_run();
  assert.equal(out, at + 3, "the answer is a slice of the input");
  assert.equal(x.punk_output_len(), 1 << 20);
  x.punk_release();
  assert.equal(x.punk_live(), 0, "releasing the slice frees the input");
}

const app = await load(bytes);
for (let i = 0; i < 20; i++) {
  assert.equal(app.run(" " + "é".repeat(100000) + " "), "é".repeat(100000));
}
assert.equal(app.live(), 0);

// A stack overflow throws a PunkError, and the next call works.
assert.equal(app.run("deep 1000"), "1000");
assert.throws(() => app.run("deep 10000000"), (e) => e instanceof PunkError && e.kind === "trap");
assert.equal(app.run("  fine  "), "fine");
assert.equal(app.live(), 0);

console.log("ok   text host: slice of the input released, stack overflow is a trap");
