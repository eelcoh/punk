// The text module from JavaScript, through the loader `punk build` writes
// next to it. test/text-module.sh runs this after `punk build`:
//
//     node test.mjs
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import assert from "node:assert/strict";
import { load, PunkError } from "./build/banner.mjs";

const wasm = readFileSync(new URL("./build/banner.wasm", import.meta.url));
const banner = await load(wasm);
const ask = (request) => JSON.parse(banner.run(JSON.stringify(request)));

// Text in and out is UTF-8, beyond ASCII both ways.
assert.deepEqual(ask({ text: "héllo 👋 世界", border: "★" }), {
  ok: true,
  banner: "★★★★★★★★★★★★★★\n★ héllo 👋 世界 ★\n★★★★★★★★★★★★★★",
});

// A request the app can't serve is an answer, not an exception.
assert.equal(ask({ text: "hi", repeat: 0 }).error, "repeat is at least 1");
assert.equal(ask({ text: 5 }).ok, false);
assert.equal(JSON.parse(banner.run("not json")).ok, false);

// A crash (here an integer overflow) throws, and the next call works.
assert.throws(
  () => ask({ text: "ab", repeat: 4611686018427387904 }),
  (e) => e instanceof PunkError && e.kind === "crash" && /overflow/.test(e.message),
);
assert.equal(ask({ text: "again" }).ok, true);

// Nothing leaks: after many calls, no host allocation is live.
for (let i = 0; i < 2000; i++) ask({ text: `call ${i} ✓`, repeat: 1 + (i % 7) });
assert.equal(banner.live(), 0);

// The loader's bounds: too much input is refused before the module sees it;
// a module whose memory grew past maxMemory is replaced, and still answers.
const small = await load(wasm, { maxInput: 16, maxMemory: 1 });
assert.throws(() => small.run("x".repeat(17)), (e) => e instanceof PunkError && e.kind === "input");
assert.equal(JSON.parse(small.run('{"text":"ok"}')).ok, true);
assert.equal(JSON.parse(small.run('{"text":"ok"}')).ok, true);

// A module that imports anything but env.punk_error is refused at load.
const foreign = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // wasm 1
  0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
  0x02, 0x09, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x01, 0x78, 0x00, 0x00, // import env.x
]);
await assert.rejects(load(foreign), (e) => e instanceof PunkError && e.kind === "load" && /env\.x/.test(e.message));

// The CommonJS loader is the same.
const require = createRequire(import.meta.url);
const cjs = await require("./build/banner.cjs").load(wasm);
assert.equal(JSON.parse(cjs.run('{"text":"cjs"}')).banner.split("\n")[1], "* cjs *");

console.log("ok   text module: UTF-8 both ways, app errors, crash and recovery, no leaks, bounds, load checks, CommonJS");
