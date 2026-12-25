// Runs in headless Chrome (test/browser.sh): starts the browser-counter
// example and the hostile fixture with the platform's shim, drives them
// and checks what the page shows, its layout, and that nothing from the
// apps became markup, script or style. Writes PASS, or the failures, into
// #verdict, which the script reads from the dumped DOM.
import { start, read, build } from "./browser.mjs";

const failures = [];
const violations = [];
document.addEventListener("securitypolicyviolation", (e) => violations.push(`${e.violatedDirective} ${e.blockedURI}`));

function expect(ok, what) {
  if (!ok) failures.push(what);
}

function near(a, b, what) {
  expect(Math.abs(a - b) <= 1, `${what}: ${a} is not ${b}`);
}

const $ = (id) => document.getElementById(`punk-app-${id}`);

async function counter() {
  const root = document.getElementById("counter");
  const app = await start(fetch("counter.wasm"), root);
  expect($("count")?.textContent === "0", `count starts at 0, not ${$("count")?.textContent}`);
  // Real elements: a <button>, a checkbox with a <label for>.
  expect($("plus")?.tagName === "BUTTON", "the + button is a <button>");
  const box = $("paused");
  expect(box?.tagName === "INPUT" && box.type === "checkbox", "the checkbox is an <input type=checkbox>");
  const label = box === null ? null : document.querySelector(`label[for="${box.id}"]`);
  expect(label?.textContent === "Paused", `the checkbox has a <label for>, not ${label?.textContent}`);
  $("plus").click();
  $("plus").click();
  $("minus").click();
  expect($("count").textContent === "1", `+ + - gives 1, not ${$("count").textContent}`);
  // The same DOM elements after a step: the shim patches, it doesn't rebuild.
  const plus = $("plus");
  $("plus").click();
  expect($("plus") === plus, "the + button is the same element after a step");
  $("paused").click();
  expect($("paused").checked, "the checkbox is ticked after a click");
  $("plus").click();
  expect($("count").textContent === "2", `paused, + does nothing: ${$("count").textContent}`);
  $("paused").click();
  $("plus").click();
  expect($("count").textContent === "3", `unpaused, + counts: ${$("count").textContent}`);
  // Layout (ADR 0027): spacing 8 between the row's children, padding 8.
  const minus = $("minus").getBoundingClientRect();
  const count = $("count").getBoundingClientRect();
  const column = root.firstElementChild.getBoundingClientRect();
  near(count.left - minus.right, 8, "spacing 8 in the row");
  near(minus.left - column.left, 8, "padding 8 at the left");
  // Border.width 1 and paddingXY 8 0 on the buttons.
  const style = getComputedStyle($("plus"));
  expect(style.borderLeftWidth === "1px" && style.paddingLeft === "8px", `the + button has border 1 and padding 8, not ${style.borderLeftWidth} ${style.paddingLeft}`);
  // Many steps leave no allocations behind.
  const before = app.live();
  for (let k = 0; k < 200; k += 1) $("plus").click();
  expect($("count").textContent === "203", `200 more clicks give 203, not ${$("count").textContent}`);
  expect(app.live() === before, `allocations stay at ${before}, not ${app.live()}`);
}

async function hostile() {
  const root = document.getElementById("hostile");
  await start(fetch("hostile.wasm"), root);
  expect(root.querySelectorAll("script, img, b, i").length === 0, "no element made from the app's text");
  expect($("script")?.textContent === "<script>alert(1)</script>", "a script tag stays text");
  expect(document.getElementById("shim-root") === null && $("shim-root") !== null, "an app id gets the prefix");
  expect(root.querySelectorAll("[id*='\"'], [id*='<']").length === 0, "an id outside [A-Za-z0-9_-] isn't used");
  const family = $("font").style.getPropertyValue("font-family");
  expect(family.startsWith("\"") && family.endsWith("monospace"), `a font name is a quoted CSS string: ${family}`);
  expect(getComputedStyle(document.body).color !== "rgb(255, 0, 0)", "a font name can't style the page");
  expect($("titled").querySelector("legend")?.textContent === "</legend><script>alert(1)</script>", "a title stays text");
  expect($("field").value === "\"><img src=x onerror=alert(1)>", `an input's value is text: ${$("field").value}`);
  expect($("field").placeholder === "<b>placeholder</b>", "a placeholder is text");
  // Typing reaches the app and comes back as the value.
  $("field").value = "typed <u>";
  $("field").dispatchEvent(new Event("input", { bubbles: true }));
  expect($("field").value === "typed <u>", "typed text goes to the app and back");
  for (const el of root.querySelectorAll("*")) {
    for (const a of el.attributes) expect(!a.name.startsWith("on"), `no inline handler (${a.name})`);
  }
}

function frames() {
  // A frame over a bound, or of another version, is refused, not drawn.
  const tooDeep = Array.from({ length: 300 }, () => ({ kind: 1, size: 1, attrs: 0, text: "", bytes: 0 }));
  tooDeep.push({ kind: 5, size: 0, attrs: 0, text: "x", bytes: 1 });
  let refused = false;
  try { build(tooDeep, []); } catch { refused = true; }
  expect(refused, "a frame 300 deep is refused");
  refused = false;
  try { build([{ kind: 1, size: 2, attrs: 0, text: "", bytes: 0 }, { kind: 5, size: 0, attrs: 0, text: "", bytes: 0 }, { kind: 5, size: 0, attrs: 0, text: "", bytes: 0 }], []); } catch { refused = true; }
  expect(refused, "an el with two children is refused");
  refused = false;
  try { read(new TextEncoder().encode("punk-browser 1 1 3 1 1 0 0 0 0 5 0 0 9:x")); } catch { refused = true; }
  expect(refused, "a text longer than the step is refused");
}

try {
  await counter();
  await hostile();
  frames();
} catch (e) {
  failures.push(`threw: ${e.stack ?? e}`);
}
for (const v of violations) failures.push(`CSP violation: ${v}`);
document.getElementById("verdict").textContent = failures.length === 0 ? "PASS" : `FAIL\n${failures.join("\n")}`;
