import { instantiateCounter } from "./host.mjs";

const button = document.querySelector("button");
const output = document.querySelector("output");
const status = document.querySelector("[role=status]");

try {
  const response = await fetch("counter.wasm");
  if (!response.ok) throw new Error(`Could not load counter.wasm (${response.status}).`);
  const counter = await instantiateCounter(await response.arrayBuffer());
  let count = 0n;
  button.onclick = () => {
    try {
      count = counter.update(count);
      output.value = String(count);
    } catch (error) {
      button.disabled = true;
      status.textContent = error.message;
    }
  };
  button.disabled = false;
} catch (error) {
  status.textContent = error.message;
}
