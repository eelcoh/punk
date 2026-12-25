// Opens test/browser/page.html in headless Chrome over the DevTools protocol
// and waits for the page's verdict. Node 22's built-in WebSocket is the only
// client, so no npm package is needed. Usage: node run.mjs CHROME URL PROFILE
import { spawn } from "node:child_process";

const [chrome, url, profile] = process.argv.slice(2);
const browser = spawn(chrome, [
  "--headless=new", "--no-sandbox", "--disable-gpu", "--no-first-run",
  "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank",
], { stdio: ["ignore", "ignore", "pipe"] });

function finish(code, message) {
  console.log(message);
  browser.kill();
  process.exit(code);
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
  if (reply.id !== undefined) pending.get(reply.id)?.(reply);
});
function send(method, params = {}) {
  const id = next++;
  socket.send(JSON.stringify({ id, method, params }));
  return new Promise((resolve) => pending.set(id, resolve));
}
await send("Runtime.enable");
await send("Page.navigate", { url });
for (;;) {
  await new Promise((resolve) => setTimeout(resolve, 200));
  const reply = await send("Runtime.evaluate", { expression: "document.getElementById('verdict')?.textContent ?? 'RUNNING'" });
  const verdict = reply.result?.result?.value ?? "RUNNING";
  if (verdict !== "RUNNING") finish(verdict === "PASS" ? 0 : 1, verdict);
}
