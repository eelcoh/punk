// Starts the app of this page: `punk build` copies this file next to
// app.wasm (an inline script would need 'unsafe-inline' in the CSP), with
// the origins of `[capabilities.http] allow` in punk.toml, and the prefix
// of the app's stored keys when it has `storage = true` (null when not),
// whether it may write to the clipboard (`clipboard = true`),
// and where its links may go and its images come from (links, mailto, images).
import { start } from "./browser.mjs";

const root = document.getElementById("app");
start(fetch("app.wasm"), root, { allow: @allow@, storage: @storage@, clipboard: @clipboard@, links: @links@, mailto: @mailto@, images: @images@ }).catch((error) => {
  const box = document.createElement("div");
  box.className = "punk-error";
  box.setAttribute("role", "alert");
  box.textContent = `The app could not start: ${error.message}`;
  root.replaceChildren(box);
});
