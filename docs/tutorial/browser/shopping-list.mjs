const form = document.querySelector("#shopping-input");
const milk = document.querySelector("#milk-bought");
const results = document.querySelector("#shopping-results");
const status = document.querySelector("#shopping-status");
const retry = document.querySelector("#shopping-retry");

let source;
let worker;
let active;
let loading = false;

async function loadSource() {
  const response = await fetch(new URL("ShoppingList.punk", import.meta.url));
  if (!response.ok) throw new Error("Could not load the notebook source.");
  return response.text();
}

function fail(message) {
  worker?.terminate();
  worker = undefined;
  active = undefined;
  status.textContent = message;
  retry.hidden = false;
}

function run() {
  if (active !== undefined) return;
  if (!source) {
    prepare();
    return;
  }
  retry.hidden = true;
  status.textContent = "Updating…";
  try {
    worker ??= new Worker(new URL("worker.mjs", import.meta.url), { type: "module" });
  } catch {
    fail("Could not start the notebook.");
    return;
  }
  active = milk.checked;
  worker.onerror = () => fail("Could not start the notebook.");
  worker.onmessage = ({ data }) => {
    if (data.phase) return;
    if (data.diagnostic) {
      fail(data.diagnostic.message);
      return;
    }

    const completed = active;
    active = undefined;
    if (milk.checked !== completed) {
      run();
      return;
    }
    try {
      const names = JSON.parse(data.values[0]);
      results.replaceChildren(...(names.length ? names : ["Everything is in the basket."]).map(name => {
        const item = document.createElement("li");
        item.textContent = name;
        return item;
      }));
    } catch {
      fail("Could not read the notebook result.");
      return;
    }
    status.textContent = "";
  };
  const edited = source.replace(/(^milkBought =\n    )False$/m, (_, prefix) => prefix + (active ? "True" : "False"));
  worker.postMessage({ source: edited, values: ["result"] });
}

async function prepare() {
  if (loading) return;
  loading = true;
  retry.hidden = true;
  try {
    source = await loadSource();
    worker = new Worker(new URL("worker.mjs", import.meta.url), { type: "module" });
    worker.onerror = () => fail("Could not start the notebook.");
    if (!results.childElementCount) run();
    else status.textContent = "";
  } catch (error) {
    fail(error.message);
  } finally {
    loading = false;
  }
}

milk.addEventListener("change", () => {
  results.replaceChildren();
  status.textContent = "Updating…";
  run();
});

form.addEventListener("submit", event => {
  event.preventDefault();
  run();
});

form.hidden = false;
prepare();
