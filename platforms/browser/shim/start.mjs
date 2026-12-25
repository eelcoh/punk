// Starts the app of this page: `punk build` copies this file next to
// app.wasm (an inline script would need 'unsafe-inline' in the CSP), with
// the origins of `[capabilities.http] allow` in punk.toml.
import { start } from "./browser.mjs";

const root = document.getElementById("app");
start(fetch("app.wasm"), root, { allow: @allow@ }).catch((error) => {
  const box = document.createElement("div");
  box.className = "punk-error";
  box.setAttribute("role", "alert");
  box.textContent = `The app could not start: ${error.message}`;
  root.replaceChildren(box);
});
