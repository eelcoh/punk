// Opens test/browser/page.html in headless Chrome over the DevTools protocol
// and waits for the page's verdict. Node 22's built-in WebSocket is the only
// client, so no npm package is needed. Usage: node run.mjs CHROME URL PROFILE [app]
//
// With `app`, URL is a page as `punk build` writes it (no #verdict): the
// verdict is PASS once the app has drawn with no error box, and FAIL on any
// Content-Security-Policy violation, which a listener installed before the
// page's own scripts collects.
//
// The page presses keys with `await press("Tab", "a", "Ctrl+d")`: a binding
// asks this script, which sends them as real keyboard input (so Tab moves
// focus and Enter presses a button, as for a person), then answers.
// `await accessible()` gives what a screen reader gets to see: the role, name
// and state (checked, pressed, heading level) of every element in the browser's accessibility tree.
import { spawn } from "node:child_process";

const [chrome, url, profile, mode] = process.argv.slice(2);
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
  if (reply.method === "Runtime.bindingCalled" && reply.params.name === "punkAccessible") {
    const id = Number(reply.params.payload);
    send("Accessibility.getFullAXTree").then((tree) => {
      // The answer is breadth first; a screen reader reads in document order.
      const byId = new Map(tree.result.nodes.map((n) => [n.nodeId, n]));
      const read = (n) => (n === undefined ? [] : [n, ...(n.childIds ?? []).flatMap((c) => read(byId.get(c)))]);
      const nodes = read(tree.result.nodes[0]).filter((n) => !n.ignored).map((n) => ({
        role: n.role?.value,
        name: n.name?.value ?? "",
        checked: n.properties?.find((p) => p.name === "checked")?.value.value ?? null,
        pressed: n.properties?.find((p) => p.name === "pressed")?.value.value ?? null,
        level: n.properties?.find((p) => p.name === "level")?.value.value ?? null,
      }));
      return send("Runtime.evaluate", { expression: `window.__punkAccessible(${id}, ${JSON.stringify(nodes)})` });
    });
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
await send("Runtime.addBinding", { name: "punkAccessible" });
await send("Page.enable");
await send("Page.addScriptToEvaluateOnNewDocument", {
  source: `window.__punkViolations = [];
document.addEventListener("securitypolicyviolation", (e) => window.__punkViolations.push(e.violatedDirective + " " + (e.blockedURI || "inline")));`,
});
// The clipboard check reads back what the app wrote, which a page may only
// do when the person allowed it. (Headless Chrome has a clipboard of its
// own, not the computer's.)
if (new URL(url).searchParams.get("suite") === "clipboard") {
  await send("Browser.grantPermissions", { origin: new URL(url).origin, permissions: ["clipboardReadWrite", "clipboardSanitizedWrite"] });
  await send("Page.bringToFront");
}
await send("Page.navigate", { url });
const VERDICT = mode === "app"
  ? `(() => {
      const v = window.__punkViolations ?? [];
      if (v.length > 0) return "FAIL\\n" + v.map((x) => "CSP violation: " + x).join("\\n");
      const root = document.getElementById("app");
      const error = root?.querySelector(".punk-error");
      if (error) return "FAIL\\n" + error.textContent;
      return root?.querySelector("[id^=punk-app-]") ? "PASS" : "RUNNING";
    })()`
  : "document.getElementById('verdict')?.textContent ?? 'RUNNING'";
let passes = 0;
for (;;) {
  await new Promise((resolve) => setTimeout(resolve, 200));
  const reply = await send("Runtime.evaluate", { expression: VERDICT });
  const verdict = reply.result?.result?.value ?? "RUNNING";
  if (verdict === "RUNNING") continue;
  // A page as built passes only once it has stayed clean for a second.
  if (mode === "app" && verdict === "PASS" && ++passes < 5) continue;
  finish(verdict === "PASS" ? 0 : 1, verdict);
}
