import { createRunner } from "./runner.mjs";
import { notebookCells } from "./notebook-example.mjs";

function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  if (className) node.className = className;
  return node;
}

function button(text, className) {
  const node = element("button", text, className);
  node.type = "button";
  return node;
}

function displayValue(value, type) {
  if (type !== "Str") return value;
  try {
    const text = JSON.parse(value);
    try {
      const json = JSON.parse(text);
      return json && typeof json === "object" ? JSON.stringify(json, null, 2) : text;
    } catch {
      return text;
    }
  } catch {
    return value;
  }
}

function mount(root, initialCells) {
  const notebook = root.dataset.punkEditor === "notebook";
  const list = element("div", "", "punk-cells");
  const run = button(notebook ? "Run all" : "Run", "punk-primary");
  const stop = button("Stop");
  const reset = button("Reset example");
  const add = button("Add cell");
  const autoRun = element("input");
  autoRun.type = "checkbox";
  const autoRunLabel = element("label", "", "punk-auto-run");
  autoRunLabel.append(autoRun, " Rerun after edits");
  const toolbar = element("div", "", "punk-toolbar");
  toolbar.append(run, stop, ...(notebook ? [add, autoRunLabel] : [reset]));
  const feedback = element("div", "", "punk-feedback");
  const status = element("span");
  status.setAttribute("role", "status");
  const jump = button("Go to error");
  jump.hidden = true;
  feedback.append(status, jump);
  root.classList.add("punk-editor");
  root.replaceChildren(...(notebook ? [toolbar] : []), list, feedback);

  const cells = [];
  const runner = createRunner();
  let pendingRun;
  let activeRun;

  function setStatus(message, state = "") {
    status.textContent = message;
    feedback.dataset.state = state;
    jump.hidden = true;
  }

  function updateControls() {
    run.disabled = Boolean(activeRun);
    stop.disabled = !activeRun;
    for (const cell of cells) {
      cell.run.disabled = Boolean(activeRun);
      cell.remove.disabled = cells.length === 1;
    }
  }

  function finish(message, state) {
    activeRun = undefined;
    updateControls();
    setStatus(message, state);
  }

  function clearOutputs() {
    for (const { output } of cells) output.hidden = true;
  }

  function changed() {
    clearTimeout(pendingRun);
    clearOutputs();
    if (activeRun) runner.interrupt();
    finish(autoRun.checked ? "Waiting for edits…" : "Edited. Run to update the result.");
    if (autoRun.checked) pendingRun = setTimeout(() => execute(cells.length), 400);
  }

  function selectError(editor, line, col = 1) {
    const preceding = editor.value.split("\n").slice(0, line - 1).join("\n");
    const start = (line === 1 ? 0 : preceding.length + 1) + Math.max(0, col - 1);
    editor.focus();
    editor.setSelectionRange(start, start + 1);
  }

  function showError(data, locations) {
    const { line, col, message, code } = data.diagnostic;
    const location = (!data.module || data.module === "Example") && line
      ? locations.find(({ start, end }) => line >= start && line <= end)
      : undefined;
    const cellLine = location && line - location.start + 1;
    const where = location
      ? `${notebook ? `Cell ${location.index + 1}, line ` : "Line "}${cellLine}:${col ?? 1}`
      : line ? `${data.module ?? "Module"}, line ${line}:${col ?? 1}` : "";
    const detail = code && !message.startsWith(code) ? `${code} · ${message}` : message;
    finish(where ? `${where} · ${detail}` : detail, "error");
    if (location) {
      jump.onclick = () => selectError(location.editor, cellLine, col);
      jump.hidden = false;
    }
  }

  async function execute(count) {
    if (activeRun) return;
    clearTimeout(pendingRun);
    clearOutputs();
    const included = cells.slice(0, count);
    const outputs = notebook
      ? included.filter(cell => cell.result.value.trim()).map(cell => ({ cell, name: cell.result.value.trim() }))
      : [{ cell: included[0], name: "result" }];
    const invalid = outputs.find(({ name }) => !/^[a-z][a-z0-9_]*$/.test(name));
    if (invalid) {
      setStatus("Use a lowercase result name such as total or grand_total, or leave it blank.", "error");
      invalid.cell.result.focus();
      return;
    }
    const names = [...new Set(outputs.map(({ name }) => name))];
    const header = notebook ? `module Example exposing (${names.length ? names.join(", ") : ".."})\n\n` : "";
    let line = notebook ? 3 : 1;
    const locations = included.map(({ editor }, index) => {
      const end = line + editor.value.split("\n").length - 1;
      const location = { editor, index, start: line, end };
      line = end + 2;
      return location;
    });
    const source = header + included.map(({ editor }) => editor.value).join("\n\n");
    const current = {};
    activeRun = current;
    updateControls();
    const data = await runner.run({ source, values: names }, phase => {
      setStatus(phase === "run" ? "Running…" : "Loading the WebAssembly engine…", "busy");
    });
    if (activeRun !== current || data.cancelled) return;
    if (data.diagnostic) {
      showError(data, locations);
      return;
    }
    for (const { cell, name } of outputs) {
      const index = names.indexOf(name);
      cell.type.textContent = data.types?.[index] ?? "";
      cell.value.textContent = displayValue(data.values[index], data.types?.[index]);
      cell.output.hidden = false;
    }
    finish(notebook ? `Ran ${count} ${count === 1 ? "cell" : "cells"}.` : "Finished.", "success");
  }

  function renumber() {
    cells.forEach((cell, index) => {
      const name = `Cell ${index + 1}`;
      cell.label.textContent = notebook ? name : "Punk source";
      cell.remove.setAttribute("aria-label", `Remove ${name.toLowerCase()}`);
      cell.run.setAttribute("aria-label", `Run through ${name.toLowerCase()}`);
    });
    updateControls();
  }

  function appendCell({ source = "", result = "" }) {
    const card = element("div", "", "punk-cell");
    const header = element("div", "", "punk-cell-header");
    const editor = element("textarea", "", "punk-source");
    editor.spellcheck = false;
    editor.wrap = "off";
    editor.autocapitalize = "off";
    editor.rows = notebook ? 5 : 12;
    editor.value = source;
    const id = `punk-source-${++editorId}`;
    const label = element("label");
    label.htmlFor = id;
    editor.id = id;
    const runCell = button("Run to here");
    const remove = button("Remove");
    const resultInput = element("input");
    resultInput.value = result;
    resultInput.spellcheck = false;
    resultInput.autocapitalize = "off";
    const resultLabel = element("label", "Result name (optional)", "punk-result-name");
    resultLabel.append(resultInput);
    const output = element("div", "", "punk-output");
    output.hidden = true;
    const outputHeader = element("div", "Result", "punk-output-header");
    const type = element("span");
    outputHeader.append(type);
    const value = element("pre");
    output.append(outputHeader, value);
    header.append(label, ...(notebook ? [runCell, remove] : [toolbar]));
    const code = element("div", "", "punk-code");
    const layer = element("pre", "", "punk-colours language-punk");
    layer.setAttribute("aria-hidden", "true");
    function refreshColours() {
      layer.textContent = editor.value + "\n";
      if (window.hljs?.getLanguage("punk")) window.hljs.highlightBlock(layer);
      layer.scrollTop = editor.scrollTop;
      layer.scrollLeft = editor.scrollLeft;
    }
    code.append(layer, editor);
    card.append(header, code, ...(notebook ? [resultLabel] : []), output);
    list.append(card);

    const cell = { card, label, editor, refreshColours, run: runCell, remove, result: resultInput, output, type, value };
    cells.push(cell);
    refreshColours();
    editor.onscroll = () => {
      layer.scrollTop = editor.scrollTop;
      layer.scrollLeft = editor.scrollLeft;
    };
    editor.oninput = () => {
      refreshColours();
      changed();
    };
    resultInput.oninput = changed;
    editor.onkeydown = event => {
      if (event.key === "Enter" && (event.ctrlKey || event.metaKey)) {
        event.preventDefault();
        execute(notebook ? cells.indexOf(cell) + 1 : cells.length);
      }
    };
    runCell.onclick = () => execute(cells.indexOf(cell) + 1);
    remove.onclick = () => {
      const index = cells.indexOf(cell);
      cells.splice(index, 1);
      card.remove();
      renumber();
      changed();
      cells[Math.min(index, cells.length - 1)].editor.focus();
    };
    renumber();
    return editor;
  }

  initialCells.forEach(appendCell);
  cells[0].editor.focus();
  run.onclick = () => execute(cells.length);
  stop.onclick = () => {
    clearTimeout(pendingRun);
    runner.interrupt();
    finish("Run stopped.");
    run.focus();
  };
  reset.onclick = () => {
    runner.reset();
    cells[0].editor.value = initialCells[0].source;
    cells[0].refreshColours();
    changed();
    setStatus("Example reset.");
    cells[0].editor.focus();
  };
  add.onclick = () => {
    appendCell({}).focus();
    changed();
  };
  autoRun.onchange = () => {
    clearTimeout(pendingRun);
    if (autoRun.checked) execute(cells.length);
    else if (!activeRun) setStatus("");
  };
}

let editorId = 0;
for (const root of document.querySelectorAll("[data-punk-editor]")) {
  const opener = root.querySelector("button");
  if (!opener) continue;
  root.hidden = false;
  opener.onclick = async () => {
    opener.disabled = true;
    const status = root.querySelector("[role=status]");
    try {
      if (root.dataset.punkEditor === "notebook") {
        mount(root, notebookCells);
      } else {
        status.textContent = "Loading example…";
        const sample = new URL(root.dataset.source ?? "JsonExample.punk", import.meta.url);
        const response = await fetch(sample);
        if (!response.ok) throw new Error(`Could not load the example (${response.status}).`);
        mount(root, [{ source: await response.text() }]);
      }
    } catch (error) {
      opener.disabled = false;
      status.textContent = error.message;
    }
  };
}
