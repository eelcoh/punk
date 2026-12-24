// GENERATED from text.mjs by cjs.sh: change text.mjs, then run sh cjs.sh.
// The loader of a punk-lang text module (ADR 0007, amendment "a text module
// platform"). `punk build` copies it next to the app's .wasm, as <name>.mjs;
// <name>.cjs is the same loader for CommonJS.
//
//     const { load } = require("./hello.cjs");
//     const hello = await load(await readFile("hello.wasm"));
//     hello.run("world"); // the app's `run : Str -> Str`
//
// A call that crashes (an integer overflow, out of memory, a stack overflow)
// throws a PunkError, and the next call gets a fresh instance. Errors that
// belong to the app come back in its output, not as exceptions.

/** A crash in the module, or a module or input the loader refuses. */
class PunkError extends Error {
  constructor(message, kind) {
    super(message);
    this.name = "PunkError";
    /** "crash", "trap", "input" or "load". */
    this.kind = kind;
  }
}

/** The version of the module contract this loader speaks. */
const ABI = 1;
const EXPORTS = ["memory", "punk_abi", "punk_input", "punk_run", "punk_output_len", "punk_release", "punk_live"];
const MiB = 1024 * 1024;

/**
 * Loads a text module: `bytes` is its .wasm (an ArrayBuffer or typed array)
 * or a compiled WebAssembly.Module. Options:
 * - `maxInput`: the largest input in bytes of UTF-8 (default 64 MiB);
 * - `maxMemory`: after a call that leaves the module's memory larger than
 *   this, the instance is replaced (default 256 MiB), since wasm memory
 *   never shrinks.
 */
async function load(bytes, options = {}) {
  const module = bytes instanceof WebAssembly.Module ? bytes : await WebAssembly.compile(bytes);
  return instantiate(module, options);
}

/** The same as `load`, without awaiting: for a Module compiled already. */
function instantiate(module, { maxInput = 64 * MiB, maxMemory = 256 * MiB } = {}) {
  check(module);
  const encoder = new TextEncoder();
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
  const lenient = new TextDecoder("utf-8");
  let crash = null;
  let x = null;
  const fresh = () => {
    x = new WebAssembly.Instance(module, {
      env: {
        punk_error(at, len) {
          crash = lenient.decode(new Uint8Array(x.memory.buffer, at, len));
        },
      },
    }).exports;
  };
  fresh();
  const abi = x.punk_abi();
  if (abi !== ABI) {
    throw new PunkError(`this module speaks contract version ${abi}, and this loader version ${ABI}: rebuild it with the punk of this loader`, "load");
  }

  function run(text) {
    if (typeof text !== "string") throw new TypeError("run takes a string");
    const input = encoder.encode(text);
    if (input.length > maxInput) {
      throw new PunkError(`input too large: ${input.length} bytes, the limit is ${maxInput}`, "input");
    }
    crash = null;
    try {
      const at = x.punk_input(input.length);
      // A new view after every call: a call may grow the memory.
      if (input.length > 0) new Uint8Array(x.memory.buffer, at, input.length).set(input);
      const out = x.punk_run();
      const text = decoder.decode(new Uint8Array(x.memory.buffer, out, x.punk_output_len()));
      x.punk_release();
      if (x.memory.buffer.byteLength > maxMemory) fresh();
      return text;
    } catch (e) {
      const error = crash !== null
        ? new PunkError(crash, "crash")
        : new PunkError(e instanceof Error ? e.message : String(e), "trap");
      crash = null;
      fresh();
      throw error;
    }
  }

  /** How many allocations the module holds between calls: 0, unless it leaks. */
  const live = () => x.punk_live();
  return { run, live };
}

function check(module) {
  const imports = WebAssembly.Module.imports(module);
  const extra = imports.filter((i) => !(i.module === "env" && i.name === "punk_error" && i.kind === "function"));
  if (extra.length > 0 || imports.length !== 1) {
    const names = extra.map((i) => `${i.module}.${i.name}`).join(", ");
    throw new PunkError(`not a punk text module: it must import only env.punk_error${names ? `, and it imports ${names}` : ""}`, "load");
  }
  const exports = new Set(WebAssembly.Module.exports(module).map((e) => e.name));
  const missing = EXPORTS.filter((name) => !exports.has(name));
  if (missing.length > 0) {
    throw new PunkError(`not a punk text module: it doesn't export ${missing.join(", ")}`, "load");
  }
}

module.exports = { ABI, PunkError, instantiate, load };
