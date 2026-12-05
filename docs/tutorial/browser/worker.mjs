import { createEvaluator } from "./evaluator.mjs";

async function load(file) {
  const response = await fetch(new URL(file + ".gz", import.meta.url));
  if (!response.ok) throw new Error(`Could not load ${file} (${response.status}).`);
  const wasm = response.body.pipeThrough(new DecompressionStream("gzip"));
  return WebAssembly.compileStreaming(new Response(wasm, {
    headers: { "Content-Type": "application/wasm" },
  }));
}

const engine = Promise.all([load("punk-translate.wasm"), load("repl.wasm")])
  .then(([translator, repl]) => ({ evaluate: createEvaluator(translator, repl) }))
  .catch(error => ({ error }));

self.onmessage = async ({ data }) => {
  try {
    const { evaluate, error } = await engine;
    if (error) throw error;
    self.postMessage({ phase: "run" });
    self.postMessage(evaluate(data.source, data.values));
  } catch (error) {
    self.postMessage({ failed: true, diagnostic: {
      message: error instanceof WebAssembly.RuntimeError
        ? "The WebAssembly evaluator stopped unexpectedly. Edit the code or run again to restart it."
        : error.message,
    } });
  }
};
