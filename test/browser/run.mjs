// Opens test/browser/page.html in headless Chrome over the DevTools protocol
// and waits for the page's verdict. Node 22's built-in WebSocket is the only
// client, so no npm package is needed. Usage: node run.mjs CHROME URL PROFILE
//
// The page presses keys with `await press("Tab", "a", "Ctrl+d")`: a binding
// asks this script, which sends them as real keyboard input (so Tab moves
// focus and Enter presses a button, as for a person), then answers.
import { spawn } from "node:child_process";

const [chrome, url, profile] = process.argv.slice(2);
const browser = spawn(chrome, [
  "--headless=new", "--no-sandbox", "--disable-gpu", "--no-first-run",
  "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] });

function finish(code, message) {
  console.log(message);
  // Exit once Chrome has, so its profile folder can be removed.
  browser.once("exit", () => process.exit(code));
  browser.kill();
  setTimeout(() => process.exit(code), 5000).unref();
}
setTimeout(() => finish(1, "no verdict within 60 s"), 60000).unref();

const endpoint = await new Promise((resolve) => {
  let seen = "";
  browser.stderr.on("data", (chunk) => {
    seen += chunk;
    const m = seen.match(/DevTools listening on (ws:\/\/\S+)/);
    if (m) resolve(m[1]);
  });
});
const port = new URL(endpoint).port;
const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const page = targets.find((t) => t.type === "page");
const socket = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((resolve) => socket.addEventListener("open", resolve));
let next = 0;
const pending = new Map();
socket.addEventListener("message", (event) => {
  const reply = JSON.parse(event.data);
  if (reply.method === "Runtime.consoleAPICalled") {
    console.error(`console: ${reply.params.args.map((a) => a.value ?? a.description).join(" ")}`);
  } else if (reply.method === "Runtime.exceptionThrown") {
    console.error(`exception: ${reply.params.exceptionDetails.exception?.description ?? reply.params.exceptionDetails.text}`);
  }
  if (reply.method === "Runtime.bindingCalled" && reply.params.name === "punkPress") {
    const { id, keys } = JSON.parse(reply.params.payload);
    pressKeys(keys).then(() => send("Runtime.evaluate", { expression: `window.__punkPressed(${Number(id)})` }));
  }
  if (reply.id !== undefined) pending.get(reply.id)?.(reply);
});

// Named keys: [key, code, Windows key code, text].
const NAMED = {
  Tab: ["Tab", "Tab", 9, ""],
  Enter: ["Enter", "Enter", 13, "\r"],
  Escape: ["Escape", "Escape", 27, ""],
  Backspace: ["Backspace", "Backspace", 8, ""],
  Delete: ["Delete", "Delete", 46, ""],
  ArrowLeft: ["ArrowLeft", "ArrowLeft", 37, ""],
  ArrowRight: ["ArrowRight", "ArrowRight", 39, ""],
  ArrowUp: ["ArrowUp", "ArrowUp", 38, ""],
  ArrowDown: ["ArrowDown", "ArrowDown", 40, ""],
  Home: ["Home", "Home", 36, ""],
  End: ["End", "End", 35, ""],
  Space: [" ", "Space", 32, " "],
};

async function pressKeys(keys) {
  for (const spec of keys) {
    const parts = spec.split("+");
    const name = parts.pop() || "+";
    let modifiers = 0;
    for (const m of parts) modifiers |= { Alt: 1, Ctrl: 2, Shift: 8 }[m] ?? 0;
    let key, code, vk, text;
    if (NAMED[name] !== undefined) {
      [key, code, vk, text] = NAMED[name];
    } else {
      key = name;
      const upper = name.toUpperCase();
      code = /^[A-Z]$/.test(upper) ? `Key${upper}` : /^[0-9]$/.test(name) ? `Digit${name}` : "";
      vk = /^[A-Z0-9]$/.test(upper) ? upper.charCodeAt(0) : 0;
      text = name;
    }
    if (modifiers & 3) text = "";
    const base = { key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk, modifiers };
    await send("Input.dispatchKeyEvent", { ...base, type: text === "" ? "rawKeyDown" : "keyDown", text, unmodifiedText: text });
    await send("Input.dispatchKeyEvent", { ...base, type: "keyUp" });
  }
}
function send(method, params = {}) {
  const id = next++;
  socket.send(JSON.stringify({ id, method, params }));
  return new Promise((resolve) => pending.set(id, resolve));
}
await send("Runtime.enable");
await send("Runtime.addBinding", { name: "punkPress" });
await send("Page.navigate", { url });
for (;;) {
  await new Promise((resolve) => setTimeout(resolve, 200));
  const reply = await send("Runtime.evaluate", { expression: "document.getElementById('verdict')?.textContent ?? 'RUNNING'" });
  const verdict = reply.result?.result?.value ?? "RUNNING";
  if (verdict !== "RUNNING") finish(verdict === "PASS" ? 0 : 1, verdict);
}
