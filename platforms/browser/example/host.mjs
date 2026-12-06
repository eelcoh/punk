const decoder = new TextDecoder();

export async function instantiateCounter(bytes) {
  const { instance } = await WebAssembly.instantiate(bytes, {
    env: {
      report_error(pointer, length) {
        const message = decoder.decode(new Uint8Array(instance.exports.memory.buffer, pointer, length));
        throw new Error(message || "The Punk app stopped.");
      },
    },
  });
  return instance.exports;
}
