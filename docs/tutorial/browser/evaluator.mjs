const encoder = new TextEncoder();
const decoder = new TextDecoder();

function exchange(wasm, alloc, process, free, freeResponse, text) {
  const input = encoder.encode(text);
  const pointer = alloc(input.length);
  if (!pointer) throw new Error("Could not allocate evaluator input.");
  let response;
  try {
    new Uint8Array(wasm.memory.buffer, pointer, input.length).set(input);
    response = process(pointer, input.length);
  } finally {
    free(pointer, input.length);
  }
  if (!response) throw new Error("The evaluator returned no response.");
  const length = new DataView(wasm.memory.buffer).getUint32(response, true);
  try {
    return JSON.parse(decoder.decode(new Uint8Array(wasm.memory.buffer, response + 4, length)));
  } finally {
    freeResponse(response, length + 4);
  }
}

export function createEvaluator(translatorModule, replModule) {
  const translator = new WebAssembly.Instance(translatorModule).exports;
  const repl = new WebAssembly.Instance(replModule).exports;
  let id = 0;

  function request(op, params) {
    const response = exchange(
      repl, repl.roc_repl_alloc, repl.roc_repl_process, repl.roc_repl_free,
      repl.roc_repl_free_response, JSON.stringify({ protocol: 1, id: ++id, op, params }),
    );
    if (!response.ok) throw new Error(response.error.message);
    return response.result;
  }

  return (source, values = ["result"]) => {
    const translation = exchange(
      translator, translator.punk_alloc, translator.punk_translate, translator.punk_free,
      translator.punk_free, source,
    );
    if (translation.diagnostic) {
      return { diagnostic: translation.diagnostic, module: translation.module };
    }
    request("set_modules", { modules: translation.modules });
    const output = request("eval", {
      source: ["import Example", ...values.map(value => `Example.${value}`)].join("\n"),
    });
    if (!output.completed) {
      const failure = output.snippets.at(-1);
      const diagnostic = failure?.diagnostics[0];
      if (!diagnostic?.message) {
        return { diagnostic: {
          message: failure?.crash?.message ?? "Check that the code type-checks and every requested result is defined.",
        } };
      }
      return { diagnostic };
    }
    const results = output.snippets.slice(1);
    return { values: results.map(snippet => snippet.value), types: results.map(snippet => snippet.type) };
  };
}
