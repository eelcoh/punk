// Runs in headless Chrome (test/browser.sh, through run.mjs). `?suite=`
// picks what to check, one app per page since keys go to the whole page:
//
// - basic: the browser-counter example and the injection fixture: what the
//   page shows, its layout, and that nothing from the apps became markup,
//   script or style;
// - radio: test/ui/radio, the same app as the tui platform's radio groups,
//   with real key presses and clicks, and what the browser tells a screen
//   reader (#646);
// - region: test/ui/region, buttons that are on or off, the current step,
//   and the parts and headings of a page (#647);
// - inputs, nested-edit, layout: the conformance fixtures in test/ui, the
//   same apps the tui platform's tests drive, with the behaviour those
//   tests check (focus, keys, dialogs) checked here with real key presses;
// - nav: the fixture test/browser/nav: fragment routes with the history
//   and the address bar, the subscription coming and going, and scrolling;
// - storage: the fixture test/browser/storage: get, set and remove under the
//   app's prefix, the caps, and a browser that refuses;
// - clipboard: the fixture test/browser/clipboard on the page `punk build`
//   wrote: a text on the clipboard after a real key press, during that
//   press, and not without one, without the capability or when the browser
//   refuses (#610);
// - http: the fixture test/browser/http on the page `punk build` wrote, under
//   its own policy, against server.py on the page's origin and on `other`
//   (allowed), with `denied` an origin it may not reach (ADR 0030);
// - markdown: examples/markdown-preview, the markdown package's blocks as
//   elements, and HTML in the text as text (#366);
// - fonts: the fixture test/browser/fonts on the page `punk build` wrote,
//   under its own policy: the font of its [fonts] loads and draws (#366);
// - links: the fixture test/browser/links on the page `punk build` wrote,
//   under its own policy: links and images that punk.toml allows, and URLs
//   from data that no link or image may have, which stay text (#364).
//
// Writes PASS, or the failures, into #verdict.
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
const focused = () => document.activeElement?.id.replace(/^punk-app-/, "") ?? "";

// Real key presses, sent by run.mjs over the DevTools protocol.
let pressSerial = 0;
const pressWaiting = new Map();
window.__punkPressed = (id) => {
  pressWaiting.get(id)?.();
  pressWaiting.delete(id);
};
function press(...keys) {
  const id = pressSerial++;
  return new Promise((resolve) => {
    pressWaiting.set(id, resolve);
    window.punkPress(JSON.stringify({ id, keys }));
  });
}
let treeSerial = 0;
const treeWaiting = new Map();
window.__punkAccessible = (id, nodes) => {
  treeWaiting.get(id)?.(nodes);
  treeWaiting.delete(id);
};
/** The browser's accessibility tree, read by run.mjs: `{ role, name, checked, pressed, level }` per element. */
function accessible() {
  const id = treeSerial++;
  return new Promise((resolve) => {
    treeWaiting.set(id, resolve);
    window.punkAccessible(String(id));
  });
}
const typed = (text) => press(...[...text]);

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
  // The box to type in fills the width of its element, and the label above starts at its left.
  const box = $("field").getBoundingClientRect();
  const above = document.querySelector(`label[for="${$("field").id}"]`).getBoundingClientRect();
  expect(Math.round(box.width) === 400, `an input is as wide as its width: ${box.width}`);
  expect(Math.round(above.left) === Math.round(box.left) && above.bottom <= box.top, `the label is above the input, at its left: ${above.left} ${box.left}`);
  // Typing reaches the app and comes back as the value.
  $("field").value = "typed <u>";
  $("field").dispatchEvent(new Event("input", { bubbles: true }));
  expect($("field").value === "typed <u>", "typed text goes to the app and back");
  for (const el of root.querySelectorAll("*")) {
    for (const a of el.attributes) expect(!a.name.startsWith("on"), `no inline handler (${a.name})`);
  }
}

/** Waits until `ok()` holds, for at most `ms`. */
async function until(ok, ms = 10000) {
  const end = Date.now() + ms;
  while (!ok()) {
    if (Date.now() > end) return false;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  return true;
}

/**
 * examples/markdown-preview (#366): the markdown package's blocks drawn by
 * the app's renderer, an edit drawn again, and HTML in the text kept as
 * text.
 */
async function markdown() {
  const root = document.getElementById("app");
  // The example's [capabilities.links], as punk build writes them into start.mjs.
  await start(fetch("markdown.wasm"), root, { links: ["https://en.wikipedia.org"] });
  const preview = $("preview");
  expect(preview !== null, "the preview is drawn");
  const runs = (want) => [...preview.querySelectorAll("*")].filter((e) => e.children.length === 0 && e.textContent === want);
  const style = (want) => (runs(want)[0] === undefined ? null : getComputedStyle(runs(want)[0]));
  expect(style("Markdown in punk")?.fontWeight === "700", "the heading is bold");
  expect(style("Markdown in punk")?.fontSize === "28px", `a level 1 heading is 28px: ${style("Markdown in punk")?.fontSize}`);
  expect(style("emphasis")?.fontStyle === "italic", "emphasis is italic");
  expect(style("strong text")?.fontWeight === "700", "strong text is bold");
  expect(style("code")?.fontFamily.includes("monospace"), "a code span is monospace");
  // A text decoration isn't inherited: look for it on the run's elements.
  const underlined = (el) => el !== null && el !== preview && (getComputedStyle(el).textDecorationLine.includes("underline") || underlined(el.parentElement));
  expect(runs("link").length === 1 && underlined(runs("link")[0]), "a link is underlined");
  // A link to an allowed site is an <a>; one to another site is text (#364).
  const anchors = [...preview.querySelectorAll("a")];
  expect(anchors.length === 2, `two links: ${anchors.length}`);
  expect(anchors[0]?.href === "https://en.wikipedia.org/wiki/Markdown" && anchors[0]?.textContent === "link", `the allowed link: ${anchors[0]?.href}`);
  expect(anchors[1] !== undefined && !anchors[1].hasAttribute("href") && anchors[1].textContent === "this one", "a link to a site punk.toml doesn't list has no href");
  expect(runs("•").length === 3, `three bullets: ${runs("•").length}`);
  expect(runs("2.").length === 1, "the ordered list counts");
  expect(runs("    Element.text model.name").length === 1, "a code block keeps its lines and their indent");
  // HTML in the text is text: nothing became an element.
  expect(root.querySelector("script, img, iframe") === null, "no element from the document's HTML");
  expect(preview.textContent.includes("<script>tag</script>"), "the tag is shown as text");
  // An edit is drawn again.
  const source = $("source");
  source.value = "## Changed\n\n<img src=x onerror=alert(1)> *done* [run](javascript:alert(1))";
  source.dispatchEvent(new Event("input", { bubbles: true }));
  await until(() => runs("Changed").length === 1);
  expect(style("Changed")?.fontSize === "24px", "a level 2 heading is 24px");
  expect(style("done")?.fontStyle === "italic", "the edit's emphasis is italic");
  expect(root.querySelector("img") === null && preview.textContent.includes("<img src=x onerror=alert(1)>"), "an <img> in the text is text");
  await until(() => runs("run").length === 1);
  const typed = [...preview.querySelectorAll("a")];
  expect(typed.length === 1 && !typed[0].hasAttribute("href"), "a javascript: link typed in the document goes nowhere");
}

/**
 * A font of the app's own (#366): build/fonts.css declares it, the page
 * loads it from its own origin under `font-src 'self'`, and the text in it
 * has the font's widths (every letter is 1 em wide), not monospace's.
 */
async function fonts() {
  await until(() => $("own") !== null);
  const width = (id) => {
    const range = document.createRange();
    range.selectNodeContents($(id));
    return range.getBoundingClientRect().width;
  };
  await document.fonts.load('20px "Punk Test"');
  await until(() => Math.abs(width("own") - 80) <= 1);
  expect(document.fonts.check('20px "Punk Test"'), "the font of [fonts] is loaded");
  near(width("own"), 80, "\"punk\" in Punk Test is 4 em wide");
  near(width("plain"), 48, "\"punk\" in monospace at 20px");
  const face = [...document.fonts].find((f) => f.family.replace(/"/g, "") === "Punk Test");
  expect(face?.status === "loaded", `the face is loaded: ${face?.status}`);
  const sheet = [...document.styleSheets].find((s) => s.href?.endsWith("/fonts.css"));
  expect(sheet !== undefined, "index.html links fonts.css");
}

/** Links and images (ADR 0027, amendment "links and images", #364). */
async function links() {
  await until(() => $("home") !== null && $("pictures") !== null);
  const home = $("home");
  expect(home.tagName === "A" && home.href === `${location.origin}${location.pathname}${location.search}#/home`, `a fragment link: ${home.href}`);
  expect(home.referrerPolicy === "no-referrer" && home.target === "" && home.rel === "", "a link has no referrer and stays in the tab");
  expect($("help").href === `${location.origin}/help`, `a path of the site: ${$("help").href}`);
  const wiki = $("wiki");
  expect(wiki.href === "https://en.wikipedia.org/wiki/Punk_rock", `an allowed origin: ${wiki.href}`);
  expect(wiki.target === "_blank" && wiki.rel === "noopener noreferrer", `newTabLink opens a new tab, without opener or referrer: ${wiki.target} ${wiki.rel}`);
  expect($("mail").href === "mailto:info@example.com?subject=Hi", `mailto with mailto = true: ${$("mail").href}`);
  // URLs from data that no link may have: no href, so text that doesn't go anywhere.
  const bad = [...$("hostile").querySelectorAll("a")];
  expect(bad.length === 13, `13 hostile links, not ${bad.length}`);
  for (const a of bad) {
    expect(!a.hasAttribute("href") && !a.hasAttribute("target"), `${a.textContent} has no href: ${a.getAttribute("href")}`);
    expect(a.tabIndex < 0 || !a.matches("[href]"), `${a.textContent} can't take focus as a link`);
  }
  const before = location.href;
  bad[0].click();
  await new Promise((resolve) => setTimeout(resolve, 100));
  expect(location.href === before, `a refused link goes nowhere: ${location.href}`);
  // Images: the app's own assets, with their description as alt text.
  const dot = $("dot");
  expect(dot.tagName === "IMG" && dot.src === new URL("assets/dot.png", location.href).href, `an asset: ${dot.src}`);
  expect(dot.alt === "\"><script>alert(1)</script>", `markup in a description stays text: ${dot.alt}`);
  expect(dot.referrerPolicy === "no-referrer" && dot.loading === "lazy" && dot.decoding === "async" && !dot.hasAttribute("crossorigin"), "an image has no referrer and loads lazily");
  await until(() => dot.complete && $("flag").complete);
  expect(dot.naturalWidth === 1, `the PNG of [assets] loads under img-src 'self': ${dot.naturalWidth}`);
  expect($("flag").naturalWidth > 0, `the SVG of [assets] loads: ${$("flag").naturalWidth}`);
  near(dot.getBoundingClientRect().width, 16, "an image is as wide as its width");
  expect($("decor").alt === "", "a decorative image has an empty alt");
  // Sources no image may have: their description, as text.
  const pictures = [...$("pictures").children];
  expect(pictures.length === 13 && pictures.every((p) => p.tagName === "DIV"), "refused images are text");
  expect(pictures[0].textContent === "refused <b>javascript:alert(1)</b>", `a refused image shows its description: ${pictures[0].textContent}`);
  // Nothing became markup or script.
  const app = document.getElementById("app");
  expect(app.querySelector("script, b, iframe") === null, "no markup from URLs or descriptions");
  expect(app.querySelectorAll("img").length === 3, `three images: ${app.querySelectorAll("img").length}`);
  // Enter on a fragment link follows it, as the browser does.
  home.focus();
  await press("Enter");
  await until(() => location.hash === "#/home", 2000);
  expect(location.hash === "#/home", `Enter follows a link: ${location.hash}`);
}

/** HTTP requests (ADR 0030): what each kind of answer becomes, and what the shim and the policy refuse. */
async function http() {
  const params = new URLSearchParams(location.search);
  const other = params.get("other");
  const denied = params.get("denied");
  const text = (id) => $(id)?.textContent ?? "";
  await until(() => $("url") !== null);
  // The request in `init`, to "/api/items" ("self").
  await until(() => text("items") !== "loading");
  expect(text("items") === "ok a=1,b=2", `init loads the items: ${text("items")}`);
  expect(text("count") === "2 items", `the app's own Success next to RemoteData's: ${text("count")}`);
  async function run(url, button, want, field = "result") {
    $("url").value = url;
    $("url").dispatchEvent(new Event("input", { bubbles: true }));
    $(button).click();
    expect(text(field) === "loading", `${button} ${url} shows loading first: ${text(field)}`);
    await until(() => text(field) !== "loading");
    expect(want(text(field)), `${button} ${url}: ${text(field)}`);
  }
  await run("/api/text", "text", (t) => t === "ok hello");
  await run(`${other}/api/text`, "text", (t) => t === "ok hello");
  // Method, body, its type and headers arrive; no cookie or referrer is sent.
  await run(`${other}/api/echo`, "put", (t) => t === "ok PUT text/plain yes Bearer abc None None hello, ünïcode");
  await run("/api/fail", "text", (t) => t.startsWith("failed BadStatus 500 broken: The server answered with status 500."));
  // The headers of an answer that failed, and of one that worked.
  await run("/api/busy", "wait", (t) => t === "wait 120 busy", "limit");
  await run("/api/text", "wait", (t) => t === `ok hello, 200 OK, text/plain; charset=utf-8, ${location.origin}/api/text`, "limit");
  // From another origin only the headers it exposes.
  await run(`${other}/api/busy`, "wait", (t) => t === "wait ? busy", "limit");
  await run(`${other}/api/busy?exposed`, "wait", (t) => t === "wait 120 busy", "limit");
  await run("/api/redirect", "wait", (t) => t === "no answer: NetworkError_", "limit");
  await run("http://[", "wait", (t) => t === "no answer: BadUrl_ http://[", "limit");
  await run("/api/big", "wait", (t) => t === "no answer: BadBody_ body over 16 MiB", "limit");
  await run(`${denied}/api/text?refused`, "wait", (t) => t === `no answer: NotAllowed_ origin ${denied}`, "limit");
  // A header can be long, and a body at the limit still arrives with it.
  await run("/api/full", "wait", (t) => t === "wait 60000 16777216", "limit");
  await run("/api/bad", "json", (t) => t.startsWith("failed BadBody ") && t.includes("name"), "items");
  await run("/api/slow", "slow", (t) => t.startsWith("failed Timeout"));
  await run("/api/redirect", "text", (t) => t.startsWith("failed NetworkError"));
  await run("/api/big", "text", (t) => t.startsWith("failed BadBody body over 16 MiB"));
  await run("http://[", "text", (t) => t.startsWith("failed BadUrl http://["));
  await run("/api/text", "cookie", (t) => t.startsWith("failed NotAllowed header Cookie"));
  await run(`${denied}/api/text?refused`, "text", (t) => t.startsWith(`failed NotAllowed origin ${denied}`));
  // 70 at once: 64 go, 6 are refused.
  $("url").value = "/api/text";
  $("url").dispatchEvent(new Event("input", { bubbles: true }));
  $("many").click();
  await until(() => text("sent") === "70");
  expect(text("sent") === "70", `70 requests answered: ${text("sent")}`);
  expect(text("result").startsWith("failed NotAllowed too many requests"), `more than 64 at once are refused: ${text("result")}`);
  // The policy stops a request that doesn't go through the shim.
  let blocked = false;
  try {
    await fetch(`${denied}/api/text?bypass`);
  } catch {
    blocked = true;
  }
  expect(blocked, "the page's policy blocks a fetch to an origin outside allow");
  await until(() => violations.some((v) => v.startsWith("connect-src")), 2000);
  const expected = violations.filter((v) => v.startsWith("connect-src") && v.includes(denied.replace(/^http:\/\//, "")));
  expect(expected.length === 1, `the bypass is the one connect-src violation: ${violations.join(", ")}`);
  violations.splice(0, violations.length, ...violations.filter((v) => !expected.includes(v)));
  const log = await (await fetch(`${other}/api/log`)).json();
  expect(!log.some((p) => p.includes("refused") || p.includes("bypass")), `no refused request reached the server: ${log.join(" ")}`);
}

/** Fragment routes and scrolling (ADR 0030). The page starts at #/start. */
async function nav() {
  const root = document.getElementById("app");
  await start(fetch("nav.wasm"), root);
  const text = (id) => $(id)?.textContent ?? "";
  const settle = () => new Promise((resolve) => setTimeout(resolve, 100));
  await until(() => text("routes") === "1");
  expect(text("route") === "/start" && text("routes") === "1", `the fragment at the start: ${text("route")} (${text("routes")})`);
  const length = history.length;
  $("push").click();
  await until(() => text("routes") === "2");
  expect(text("route") === "/matches/12 ü#x", `Nav.push: ${text("route")}`);
  expect(location.hash === "#/matches/12%20%C3%BC%23x", `the fragment is encoded in the URL: ${location.hash}`);
  expect(history.length === length + 1, `Nav.push adds an entry: ${history.length} after ${length}`);
  $("replace").click();
  await until(() => text("routes") === "3");
  expect(text("route") === "/replaced" && history.length === length + 1, `Nav.replace: ${text("route")}, ${history.length} entries`);
  $("back").click();
  await until(() => text("routes") === "4");
  expect(text("route") === "/start", `Nav.back: ${text("route")}`);
  history.forward();
  await until(() => text("routes") === "5");
  expect(text("route") === "/replaced", `the forward button: ${text("route")}`);
  location.hash = "#/typed%2Fhere";
  await until(() => text("routes") === "6");
  expect(text("route") === "/typed/here", `a typed fragment, decoded: ${text("route")}`);
  await settle();
  expect(text("routes") === "6", `each change once: ${text("routes")}`);
  // Off: no messages; on again: the fragment as it is then.
  $("toggle").click();
  location.hash = "#/while-off";
  await settle();
  expect(text("routes") === "6", `no route while not listening: ${text("routes")}`);
  $("toggle").click();
  await until(() => text("routes") === "7");
  expect(text("route") === "/while-off", `listening again gives the fragment: ${text("route")}`);
  // A fragment can't leave the document.
  const path = location.pathname;
  $("escape").click();
  await until(() => text("routes") === "8");
  expect(location.pathname === path && location.host === "127.0.0.1:" + location.port, `a pushed fragment stays in the document: ${location.href}`);
  expect(text("route") === "//evil.example/x", `the fragment as text: ${text("route")}`);
  // Scrolling.
  $("bottom").click();
  await settle();
  const end = $("end").getBoundingClientRect();
  expect(window.scrollY > 0 && end.top >= 0 && end.top < innerHeight, `Cmd.scrollTo "end": scrollY ${window.scrollY}, end at ${end.top}`);
  $("end").click();
  await settle();
  expect(window.scrollY === 0, `Cmd.scrollToTop: scrollY ${window.scrollY}`);
}

/** The size of the window (ADR 0030, amendment): the app in a frame that the test makes wider and smaller. */
async function viewportSuite() {
  const css = await (await fetch("browser.css")).text();
  const frame = document.createElement("iframe");
  frame.style.cssText = "width: 800px; height: 400px; border: 0";
  frame.srcdoc = "<!doctype html>";
  document.body.append(frame);
  await new Promise((resolve) => frame.addEventListener("load", resolve, { once: true }));
  const doc = frame.contentDocument;
  const win = frame.contentWindow;
  const style = doc.createElement("style");
  style.textContent = css;
  doc.head.append(style);
  const root = doc.createElement("div");
  doc.body.append(root);
  const text = (id) => doc.getElementById(`punk-app-${id}`)?.textContent ?? "";
  const toggle = () => doc.getElementById("punk-app-toggle").click();
  const settle = () => new Promise((resolve) => setTimeout(resolve, 100));
  const app = await start(fetch("viewport.wasm"), root);
  await new Promise((resolve) => win.requestAnimationFrame(resolve));
  expect(text("size") === "800 x 400" && text("sizes") === "1", `the size before the first paint: ${text("size")} (${text("sizes")})`);
  frame.style.width = "360px";
  await until(() => text("sizes") === "2");
  expect(text("size") === "360 x 400", `a smaller window: ${text("size")}`);
  // Many changes in one frame are one message, with the last size.
  for (const width of [500, 600, 700]) {
    frame.style.width = `${width}px`;
    void win.innerWidth;
    win.dispatchEvent(new win.Event("resize"));
  }
  await until(() => text("size") === "700 x 400");
  await settle();
  expect(text("sizes") === "3", `one message per frame: ${text("sizes")}`);
  // The same size again is no change, and neither is a scroll bar.
  win.dispatchEvent(new win.Event("resize"));
  await settle();
  doc.body.style.minHeight = "2000px";
  await settle();
  expect(text("sizes") === "3", `no message without a change: ${text("sizes")}`);
  doc.body.style.minHeight = "";
  // Off: no messages; on again: the size as it is then.
  toggle();
  frame.style.height = "300px";
  await settle();
  expect(text("sizes") === "3", `no size while not listening: ${text("sizes")}`);
  toggle();
  await until(() => text("sizes") === "4");
  expect(text("size") === "700 x 300", `listening again gives the size: ${text("size")}`);
  app.stop();
  frame.style.width = "400px";
  await settle();
  expect(text("size") === "700 x 300", `nothing after the app stopped: ${text("size")}`);
}

/** The browser's storage (ADR 0030), under the prefix `punk:storage:`. */
async function storageSuite() {
  localStorage.clear();
  localStorage.setItem("count", "not the app's");
  localStorage.setItem("punk:other:count", "another app's");
  const root = document.getElementById("app");
  let app = await start(fetch("storage.wasm"), root, { storage: "punk:storage:" });
  const text = (id) => $(id)?.textContent ?? "";
  const type = (id, value) => {
    $(id).value = value;
    $(id).dispatchEvent(new Event("input", { bubbles: true }));
  };
  async function ask(button, field, want) {
    if ($(button) === null) throw new Error(`no ${button}: ${root.textContent.slice(0, 300)}`);
    $(button).click();
    await until(() => text(field) !== "asking" && text(field) !== "saving");
    expect(text(field) === want, `${button} ${$("key").value}: ${text(field)}, not ${want}`);
  }
  await ask("get", "got", "nothing");
  type("value", "5 ü");
  await ask("set", "saved", "ok");
  expect(localStorage.getItem("punk:storage:count") === "5 ü", `stored under the prefix: ${localStorage.getItem("punk:storage:count")}`);
  expect(localStorage.getItem("count") === "not the app's" && localStorage.getItem("punk:other:count") === "another app's", "other keys stay as they are");
  await ask("get", "got", "just 5 ü");
  $("remove").click();
  await until(() => localStorage.getItem("punk:storage:count") === null);
  await ask("get", "got", "nothing");
  // The caps: a key of 256 bytes, a value of 64 KiB, 1 MiB in all.
  type("key", "k".repeat(257));
  await ask("set", "saved", "too large");
  await ask("get", "got", "nothing");
  type("key", "big");
  $("big").click();
  await ask("set", "saved", "too large");
  $("large").click();
  let refused = 0;
  for (let k = 0; k < 20; k += 1) {
    type("key", `fill${k}`);
    $("set").click();
    await until(() => text("saved") !== "saving");
    if (text("saved") === "too large") refused += 1;
  }
  let total = 0;
  for (let i = 0; i < localStorage.length; i += 1) {
    const key = localStorage.key(i);
    if (key.startsWith("punk:storage:")) total += new TextEncoder().encode(key.slice(13) + localStorage.getItem(key)).length;
  }
  expect(refused === 3 && total <= 1024 * 1024, `1 MiB in all: ${refused} refused, ${total} bytes stored`);
  // A browser that refuses: get is Nothing, set is Unavailable.
  const { getItem, setItem } = Storage.prototype;
  Storage.prototype.getItem = () => {
    throw new DOMException("refused", "SecurityError");
  };
  Storage.prototype.setItem = () => {
    throw new DOMException("full", "QuotaExceededError");
  };
  type("key", "fill0");
  await ask("get", "got", "nothing");
  type("key", "other");
  type("value", "v");
  await ask("set", "saved", "unavailable");
  Storage.prototype.getItem = getItem;
  Storage.prototype.setItem = setItem;
  // Apps `a` and `a:b` side by side: `punk build` percent-encodes `:` in a
  // name (project_cli.zig), so `a` with key `b:x` is not `a:b` with key `x`.
  for (const [prefix, key, value] of [["punk:a:", "b:x", "from a"], ["punk:a%3Ab:", "x", "from a:b"]]) {
    app.stop();
    root.replaceChildren();
    app = await start(fetch("storage.wasm"), root, { storage: prefix });
    type("key", key);
    type("value", value);
    await ask("set", "saved", "ok");
  }
  await ask("get", "got", "just from a:b");
  app.stop();
  root.replaceChildren();
  app = await start(fetch("storage.wasm"), root, { storage: "punk:a:" });
  type("key", "b:x");
  await ask("get", "got", "just from a");
  // Without `storage = true` the page stores nothing.
  app.stop();
  root.replaceChildren();
  app = await start(fetch("storage.wasm"), root);
  type("key", "fill0");
  await ask("get", "got", "nothing");
  type("value", "v");
  await ask("set", "saved", "unavailable");
  localStorage.clear();
}

/** The browser's clipboard (ADR 0030, amendment), on the page as built. */
async function clipboardSuite() {
  await until(() => $("copy") !== null);
  const board = navigator.clipboard;
  const type = (value) => {
    $("text").value = value;
    $("text").dispatchEvent(new Event("input", { bubbles: true }));
  };
  /** Does `act`, and gives what the page says once the app has its answer. */
  async function after(act) {
    const before = Number($("answers").textContent);
    await act();
    await until(() => Number($("answers").textContent) === before + 1);
    return $("note").textContent;
  }
  /** Enter on the button, as a person presses it. */
  const enter = () => {
    $("copy").focus();
    return press("Enter");
  };
  // First, before any key: a page can't replace the clipboard by itself.
  // (`click()` in a script is no click of a person.)
  await board.writeText("someone's own");
  type("https://app.example/#/mine/4f3a?x=1&y=é 🎸\nsecond line");
  let note = await after(() => $("copy").click());
  expect(note === "unavailable", `without a click or a key: ${note}, not unavailable`);
  expect(await board.readText() === "someone's own", "without a click or a key the clipboard keeps its text");
  note = await after(enter);
  expect(note === "copied", `Enter on the button: ${note}, not copied`);
  expect(await board.readText() === $("text").value, `the clipboard has ${JSON.stringify(await board.readText())}`);
  type("");
  note = await after(enter);
  expect(note === "copied" && await board.readText() === "", `an empty text empties the clipboard: ${note}`);
  // The write is asked for during the event itself: Safari refuses it later.
  let inside = false;
  const asked = [];
  window.addEventListener("click", () => { inside = true; }, { capture: true });
  window.addEventListener("click", () => { inside = false; });
  board.writeText = (text) => {
    asked.push(`${text} ${inside}`);
    return Promise.reject(new DOMException("refused", "NotAllowedError"));
  };
  type("late");
  note = await after(enter);
  expect(asked.join() === "late true", `writeText runs once, inside the click: ${asked.join()}`);
  expect(note === "unavailable", `a browser that refuses: ${note}, not unavailable`);
  delete board.writeText;
  // A page that isn't secure has no `navigator.clipboard`.
  Object.defineProperty(navigator, "clipboard", { value: undefined, configurable: true });
  note = await after(enter);
  expect(note === "unavailable", `a page that isn't secure: ${note}, not unavailable`);
  delete navigator.clipboard;
  // Without `clipboard = true` in punk.toml, also after a key press.
  const other = document.createElement("div");
  document.getElementById("app").remove();
  document.body.append(other);
  await start(fetch("app.wasm"), other);
  type("not allowed");
  note = await after(enter);
  expect(note === "unavailable", `without the capability: ${note}, not unavailable`);
  expect(await board.readText() === "", "without the capability the clipboard keeps its text");
}

/**
 * examples/tutorial/bookshelf as `punk build` wrote it, under its own
 * policy: the list over HTTP, a book's own address, the back button, a book
 * that isn't there, and what was read kept in storage: the page loads
 * again at the end, and the second visit has the tick.
 */
async function bookshelf() {
  const again = sessionStorage.getItem("bookshelf") === "again";
  const text = (id) => $(id)?.textContent ?? "";
  const shows = (part) => document.body.textContent.includes(part);
  await until(() => $("book-5") !== null);
  expect([1, 2, 3, 4, 5, 6].map((n) => $(`book-${n}`) !== null).join() === "true,true,true,true,true,false", "the shelf lists the five books");
  if (again) {
    await until(() => $("read-2").checked);
    expect($("read-2").checked && !$("read-1").checked, "a second visit remembers what was read");
    return;
  }
  expect(localStorage.getItem("punk:bookshelf:read") === null, "nothing stored before a tick");
  $("read-2").click();
  await until(() => localStorage.getItem("punk:bookshelf:read") !== null);
  const listed = () => [1, 2, 3, 4, 5].filter((n) => $(`book-${n}`) !== null).join();
  const show = [...$("shown").querySelectorAll("input[type=radio]")];
  expect(show.length === 3 && show[0].checked && $("shown").getAttribute("aria-label") === "Which books to show", "a choice of what to show");
  show[1].click();
  expect(listed() === "2" && show[1].checked, `only what was read: ${listed()}`);
  show[2].click();
  expect(listed() === "1,3,4,5", `only what wasn't read: ${listed()}`);
  show[0].click();
  expect(localStorage.getItem("punk:bookshelf:read") === "[2]", `ticks are stored as JSON: ${localStorage.getItem("punk:bookshelf:read")}`);
  $("book-3").click();
  await until(() => $("details") !== null);
  expect(location.hash === "#/books/3", `a book has its own address: ${location.hash}`);
  expect(shows("The Remains of the Day") && shows("Kazuo Ishiguro, 1989") && shows("Not read yet."), `the book's details: ${text("details")}`);
  $("back").click();
  await until(() => $("book-1") !== null);
  expect(location.hash === "" || location.hash === "#", `back to the shelf: ${location.hash}`);
  location.hash = "#/books/2";
  await until(() => $("details") !== null);
  expect(shows("Kindred") === false && shows("Invisible Cities") && shows("You have read this one."), `a typed address loads its book: ${text("details")}`);
  location.hash = "#/books/9";
  await until(() => shows("This book didn't load"));
  expect(shows("status 404"), "a missing book says why");
  location.hash = "#/nowhere";
  await until(() => shows("There is no page /nowhere."));
  history.back();
  await until(() => shows("This book didn't load"));
  // The second visit, with no verdict before it.
  if (failures.length > 0) return;
  sessionStorage.setItem("bookshelf", "again");
  location.hash = "";
  location.reload();
  await new Promise(() => {});
}

/** test/ui/time (#365): Time.here in Europe/Amsterdam (run.mjs gets TZ), across summer time. */
async function time() {
  const root = document.getElementById("app");
  await start(fetch("ui-time.wasm"), root);
  await until(() => $("times") !== null);
  const lines = [...$("times").querySelectorAll(".punk-text")].map((el) => el.textContent);
  const want = [
    "Thu 2026-01-15 13:00:00 | Thu 2026-01-15 12:00:00",
    "Sun 2026-03-29 01:59:00 | Sun 2026-03-29 00:59:00",
    "Sun 2026-03-29 03:00:00 | Sun 2026-03-29 01:00:00",
    "Wed 2026-07-15 14:00:00 | Wed 2026-07-15 12:00:00",
    "Sun 2026-10-25 02:59:00 | Sun 2026-10-25 00:59:00",
    "Sun 2026-10-25 02:00:00 | Sun 2026-10-25 01:00:00",
  ];
  expect(JSON.stringify(lines) === JSON.stringify(want), `the page's zone across summer time:\n${lines.join("\n")}`);
}

/** test/ui/styling (#366): elm-ui's look attributes and `wrappedRow`, as computed styles. */
async function styling() {
  const root = document.getElementById("app");
  await start(fetch("ui-styling.wasm"), root);
  const css = (id) => getComputedStyle($(id));
  // wrappedRow: five words in 120 px, two on the first line and the third below, 16 px apart.
  const words = [...$("wrapped").children].map((c) => c.getBoundingClientRect());
  expect(words.length === 5, `five words: ${words.length}`);
  expect(words[1].top === words[0].top && words[2].top > words[0].bottom, `the third word wraps: ${words.map((r) => r.top).join(" ")}`);
  expect(Math.round(words[2].top - words[0].bottom) === 16, `16 px between lines: ${words[2].top - words[0].bottom}`);
  expect(words.every((r) => r.right <= $("wrapped").getBoundingClientRect().right + 0.5), "no word outside the row");
  expect(css("wrapped").flexWrap === "wrap", `flex-wrap: ${css("wrapped").flexWrap}`);
  // Border sides and styles.
  const under = css("underlined");
  expect(under.borderBottomWidth === "1px" && under.borderTopWidth === "0px" && under.borderLeftWidth === "0px" && under.borderBottomStyle === "solid", `widthEach: ${under.borderWidth} ${under.borderStyle}`);
  expect(css("dashed").borderTopStyle === "dashed" && css("dotted").borderTopStyle === "dotted", `dashed and dotted: ${css("dashed").borderTopStyle} ${css("dotted").borderTopStyle}`);
  // Weights, the last one winning.
  expect(css("medium").fontWeight === "500" && css("semibold").fontWeight === "600" && css("regular").fontWeight === "400", `weights: ${css("medium").fontWeight} ${css("semibold").fontWeight} ${css("regular").fontWeight}`);
  // Colours with alpha.
  expect(css("clear").backgroundColor === "rgba(255, 0, 0, 0)", `alpha 0: ${css("clear").backgroundColor}`);
  expect(css("half").backgroundColor === "rgba(0, 0, 255, 0.5)", `alpha 0.5: ${css("half").backgroundColor}`);
  // The browser-only ones.
  const look = css("browser-only");
  expect(look.opacity === "0.5" && look.cursor === "pointer" && look.overflowX === "hidden" && look.overflowY !== "hidden", `alpha, pointer, clipX: ${look.opacity} ${look.cursor} ${look.overflowX} ${look.overflowY}`);
  expect(look.letterSpacing === "1.5px" && look.wordSpacing === "2px", `letter and word spacing: ${look.letterSpacing} ${look.wordSpacing}`);
  expect(look.boxShadow === "rgba(0, 0, 0, 0.25) 2px 3px 4px 1px, rgb(255, 0, 0) 0px 0px 4px 2px inset", `shadows: ${look.boxShadow}`);
  // States: a class and a custom property per decoration; focus shows them, width is no decoration.
  const go = $("go");
  const classes = [...go.classList].filter((c) => /^punk-(hover|focus|down)-/.test(c)).sort().join(" ");
  expect(classes === "punk-down-color punk-down-lines punk-focus-bg punk-focus-weight punk-hover-bg", `state classes: ${classes}`);
  expect(go.style.getPropertyValue("--punk-hover-bg") === "#c80000", `mouseOver's colour: ${go.style.getPropertyValue("--punk-hover-bg")}`);
  expect(getComputedStyle(go).backgroundColor !== "rgb(0, 128, 0)", "not green before focus");
  go.focus();
  expect(getComputedStyle(go).backgroundColor === "rgb(0, 128, 0)" && getComputedStyle(go).fontWeight === "700", `focused: ${getComputedStyle(go).backgroundColor} ${getComputedStyle(go).fontWeight}`);
  expect(go.getBoundingClientRect().width < 100, `focused doesn't set the width: ${go.getBoundingClientRect().width}`);
}

/** test/ui/text-inputs (#365): several lines, passwords and a number, with real keys. */
async function textInputs() {
  const root = document.getElementById("app");
  await start(fetch("ui-text-inputs.wasm"), root);
  const echo = () => shown(root, /\|/);
  const notes = $("notes");
  expect(notes?.tagName === "TEXTAREA" && focused() === "notes", `several lines are a focused <textarea>: ${notes?.tagName} ${focused()}`);
  expect(notes.rows === 2 && notes.spellcheck, `rows as lines, spellcheck on: ${notes.rows} ${notes.spellcheck}`);
  expect(echo() === "|||7|0", `start: ${echo()}`);
  // Enter starts a line; Up and Down move inside, and go to the app on the first and last line.
  notes.setSelectionRange(7, 7);
  await press("Enter", "t", "h", "r", "e", "e");
  expect(echo() === "|||13|0" && notes.value === "one\ntwo\nthree", `Enter in several lines: ${echo()} ${JSON.stringify(notes.value)}`);
  expect($("notes").rows === 3, `the field grows: ${$("notes").rows}`);
  await press("ArrowUp");
  expect(echo().endsWith("|0"), `Up on the third line stays: ${echo()}`);
  $("notes").setSelectionRange(0, 0);
  await press("ArrowUp");
  expect(echo().endsWith("|1"), `Up on the first line goes to the app: ${echo()}`);
  // Passwords: hidden, with the browser's autocomplete names.
  await press("Tab");
  const password = $("password");
  expect(focused() === "password" && password.type === "password" && password.autocomplete === "current-password", `the current password: ${focused()} ${password.type} ${password.autocomplete}`);
  await press("h", "u", "n", "t", "e", "r", "2");
  await press("Tab");
  const fresh = $("new-password");
  expect(fresh.type === "password" && fresh.autocomplete === "new-password" && fresh.getAttribute("aria-label") === "New password", `the new password: ${fresh.type} ${fresh.autocomplete}`);
  // `labelHidden` takes no room next to the box, so no gap either.
  const [field, inside] = [fresh.parentElement.getBoundingClientRect(), fresh.getBoundingClientRect()];
  expect(inside.left === field.left && inside.right === field.right, `an input with a hidden label fills its element: ${inside.width} of ${field.width}`);
  await press("x");
  expect(echo() === "hunter2|x||13|1", `typed into both: ${echo()}`);
  // Show turns both into text, in the same elements.
  await press("Tab", "Space");
  expect($("password") === password && password.type === "text" && fresh.type === "text", `shown: ${password.type} ${fresh.type}`);
  // A number: only a hint for the keyboard.
  await press("Tab");
  const score = $("score");
  expect(focused() === "score" && score.getAttribute("inputmode") === "numeric" && score.type === "text", `a number: ${score.getAttribute("inputmode")} ${score.type}`);
  await press("3", "a");
  expect(echo() === "hunter2|x|3a|13|1", `the number field takes any text: ${echo()}`);
  expect(password.getAttribute("inputmode") === null && notes.getAttribute("autocomplete") === null, "the others get no hints");
}

/** Items with ids keep their DOM element, and its focus, when they move. */
async function reorder() {
  const root = document.getElementById("app");
  await start(fetch("reorder.wasm"), root);
  const order = () => [...root.querySelectorAll("button")].map((b) => b.textContent).join("");
  const b = $("item-b");
  b.focus();
  await press("r");
  expect(order() === "dcba", `r reverses: ${order()}`);
  expect($("item-b") === b, "item b is the same element after it moved");
  expect(focused() === "item-b", `item b keeps focus when it moves: ${focused()}`);
  await press("d");
  expect(order() === "cba" && $("item-b") === b && focused() === "item-b", `d drops the first: ${order()} ${focused()}`);
  await press("Enter");
  expect($("picked").textContent === "b", `Enter presses the moved button: ${$("picked").textContent}`);
}

/** The app `punk new browser` makes: a form, used with the keyboard only. */
async function form() {
  const root = document.getElementById("app");
  await start(fetch("form.wasm"), root);
  const r = (id) => $(id).getBoundingClientRect();
  expect(focused() === "name", `the form starts on its name: ${focused()}`);
  const label = document.querySelector(`label[for="${$("name").id}"]`);
  expect(label?.textContent === "Your name", `the input has its label: ${label?.textContent}`);
  await typed("Ada");
  await press("Tab", "Space", "Tab", "Enter");
  expect($("news").checked, "Space ticks the checkbox");
  expect($("thanks")?.textContent === "Thanks, Ada! News is on its way.", `Enter on Send: ${$("thanks")?.textContent}`);
  expect(r("send").width < r("name").width, "the button is as wide as its label");
}

/**
 * The focus-restore stack (ADR 0027 overlays amendment): one saved focus per
 * open dialog, found again by id, then path, when its opener was drawn anew.
 */
async function dialogs() {
  const root = document.getElementById("app");
  await start(fetch("dialogs.wasm"), root);
  const opener = $("opener");
  opener.focus();
  await press("Enter");
  expect(focused() === "outer-first", `the outer dialog takes focus: ${focused()}`);
  expect($("opener") !== opener, "the opener is drawn anew while the dialog is open");
  await press("Enter");
  expect(focused() === "inner-close", `the inner dialog takes focus: ${focused()}`);
  expect($("outer-first").closest("[inert]") !== null, "the outer dialog is inert behind the inner one");
  // Closing the inner dialog returns to where focus was in the outer one.
  await press("Enter");
  expect(focused() === "outer-first", `closing the inner dialog returns to the outer's opener: ${focused()}`);
  await press("Enter");
  expect(focused() === "inner-close", `the inner dialog again: ${focused()}`);
  await press("Escape");
  expect(focused() === "outer-first", `Esc on the inner returns to outer-first: ${focused()}`);
  await press("Tab");
  expect(focused() === "outer-close", `Tab in the outer dialog: ${focused()}`);
  // Closing the outer dialog returns to the opener drawn anew, by id.
  await press("Enter");
  expect(document.activeElement === $("opener"), `focus returns to the new opener: ${focused()}`);
  // An opener without an id is found by its path.
  await press("Tab");
  const second = document.activeElement;
  expect(second?.textContent === "Open too", `Tab to the second opener: ${second?.textContent}`);
  await press("Enter", "Enter", "Escape", "Escape");
  expect(document.activeElement?.textContent === "Open too" && document.activeElement !== second, `focus returns to the second opener by its path: ${document.activeElement?.textContent}`);
  expect(root.querySelector("[inert]") === null, "nothing is inert after the dialogs");
}

/**
 * The host's input buffer at the edges (review of #459): sizes around the
 * shim's 1 MiB cap and far past it, straight into a fresh module each time.
 * A size the memory can hold is a normal step that leaves no allocation
 * behind; a size it can't is a clean trap with a message, never a step.
 */
async function inputSizes() {
  const module = await WebAssembly.compileStreaming(fetch("counter.wasm"));
  const MiB = 1024 * 1024;
  for (const size of [0, 1, MiB - 1, MiB, MiB + 1, 16 * MiB, 2 ** 31 - 1, 2 ** 32 - 1]) {
    let crash = null;
    let x = null;
    x = (await WebAssembly.instantiate(module, { env: { punk_error(at, len) { crash = new TextDecoder().decode(new Uint8Array(x.memory.buffer, at, len)); } } })).exports;
    x.punk_init();
    x.punk_release();
    const before = x.punk_live();
    // An event for a handler the frame doesn't have: the app ignores it.
    const head = new TextEncoder().encode("1 99 0\n");
    let stepped = false;
    try {
      const to = x.punk_input(size);
      if (size >= head.length) {
        const bytes = new Uint8Array(x.memory.buffer, to, size);
        bytes.fill(0x61);
        bytes.set(head);
      }
      x.punk_step(1);
      x.punk_release();
      stepped = true;
    } catch (e) {
      expect(e instanceof WebAssembly.RuntimeError && crash !== null, `input of ${size} bytes traps with a message, not ${e}`);
    }
    if (size <= 16 * MiB) {
      expect(stepped, `an input of ${size} bytes is a step: ${crash}`);
      if (stepped) expect(x.punk_live() === before, `an input of ${size} bytes leaves no allocation: ${x.punk_live()} vs ${before}`);
    } else {
      expect(!stepped, `an input of ${size} bytes is refused`);
    }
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
  // Radio groups (#646), as `refuses_a_broken_radio_group` in the tui host's frame.rs.
  const label = { kind: 5, size: 0, attrs: 0, text: "a", bytes: 1 };
  const n = (kind, size, attrs) => ({ kind, size, attrs, text: "", bytes: 0 });
  const a = (tag, a, b = 0) => ({ tag, a, b, text: "", bytes: 0 });
  const radioFrame = (says, same, across = 0) => () => build(
    [n(14, 1 + same.length, 1), label, ...same.flatMap(() => [n(15, 1, 2), label])],
    [a(70, says, across), ...same.flatMap((s, k) => [a(71, k), a(62, s)])],
  );
  const refuses = (make, what) => {
    let ok = false;
    try { make(); } catch { ok = true; }
    expect(ok, `refused: ${what}`);
  };
  for (const [says, same] of [[1, [0, 1, 1]], [-1, [0, 0]], [-1, []]]) {
    try { radioFrame(says, same)(); } catch (e) { failures.push(`a good radio group ${says} [${same}]: ${e.message}`); }
  }
  for (const [says, same] of [[2, [0, 1]], [-2, [0, 0]], [1, [1, 1]], [-1, [1, 0]], [0, [0, 0]], [0, []], [0, [2]]]) {
    refuses(radioFrame(says, same), `a radio group that says ${says} of [${same}]`);
  }
  refuses(radioFrame(-1, [0], 2), "a radio group in a third direction");
  refuses(() => build([n(14, 0, 1)], [a(70, -1)]), "a radio group without a label");
  refuses(() => build([n(14, 1, 1), n(15, 1, 2), label], [a(70, -1), a(71, 0), a(62, 0)]), "an option in the place of the label");
  refuses(() => build([n(14, 2, 1), label, label], [a(70, -1)]), "something else among the options");
  refuses(() => build([n(15, 1, 2), label], [a(71, 0), a(62, 0)]), "an option outside a group");
  refuses(() => build([n(14, 2, 1), label, n(15, 1, 1), label], [a(70, -1), a(62, 0)]), "an option without a handler");
  refuses(() => build([n(14, 2, 1), label, n(15, 1, 2), label], [a(70, -1), a(71, -1), a(62, 0)]), "an option with handler -1");
  refuses(() => build([{ ...label, attrs: 1 }], [a(70, -1)]), "the tag of a group on a text");
  refuses(() => build([n(16, 0, 0)], []), "an unknown kind");
  // `Input.pressed` and `Region` (#647), with values they can't have.
  for (const kind of [1, 6]) {
    for (const good of [a(72, 0), a(72, 1), a(73, 1), a(74, 1), a(74, 4), a(74, 5, 1), a(74, 5, 6), a(75, 0)]) {
      try { build([n(kind, 1, 1), label], [good]); } catch (e) { failures.push(`attribute ${good.tag} ${good.a} ${good.b} on kind ${kind}: ${e.message}`); }
    }
    for (const wrong of [a(72, 2), a(72, -1), a(72, 1, 1), a(73, 0), a(73, 2), a(74, 0), a(74, 6), a(74, 1, 1), a(74, 5), a(74, 5, 7)]) {
      refuses(() => build([n(kind, 1, 1), label], [wrong]), `attribute ${wrong.tag} with ${wrong.a} and ${wrong.b} on kind ${kind}`);
    }
  }
  refused = false;
  try { read(new TextEncoder().encode("punk-browser 3 1 4 1 1 0 0 0 0 0 0 5 0 0 9:x")); } catch { refused = true; }
  expect(refused, "a text longer than the step is refused");
}

/** The text of the app's element that `pattern` matches, or "". */
function shown(root, pattern) {
  return [...root.querySelectorAll(".punk-text")].map((el) => el.textContent).find((t) => pattern.test(t)) ?? "";
}

async function radio() {
  const root = document.getElementById("app");
  const app = await start(fetch("ui-radio.wasm"), root);
  const text = (id) => $(id)?.textContent ?? "";
  const options = (id) => [...$(id).querySelectorAll("input[type=radio]")];
  /** Which option of a group is marked, counted from 0, or -1. */
  const chosen = (id) => options(id).findIndex((o) => o.checked);
  /** The option with the focus, as `group:option`. */
  const at = () => {
    for (const id of ["sizes", "locked", "twins", "answer"]) {
      const k = $(id) === null ? -1 : options(id).indexOf(document.activeElement);
      if (k >= 0) return `${id}:${k}`;
    }
    return document.activeElement?.tagName ?? "";
  };
  const is = (got, want, what) => expect(got === want, `${what}: ${got}, not ${want}`);
  // What a screen reader gets: groups and options with their names, and what is chosen.
  const tree = async () => (await accessible())
    .filter((n) => n.role === "radiogroup" || n.role === "radio")
    .map((n) => (n.role === "radio" ? `${n.checked === "true" ? "*" : "-"}${n.name}` : `[${n.name}]`)).join(" ");
  is(await tree(), "[Size] -Small -Medium -Large 大大 [Locked] -One *Two [Twins] *A -A too -B", "the accessibility tree");
  is(new Set(["sizes", "locked", "twins"].flatMap((id) => options(id).map((o) => o.name))).size, 3, "each group has a name of its own");
  // One stop per group: the first option while none is chosen, else the chosen one.
  await press("Tab");
  is(at(), "sizes:0", "Tab into a group without a choice");
  await press("Tab");
  is(at(), "locked:1", "Tab into a group with a choice");
  await press("Tab");
  is(at(), "twins:0", "Tab into the third group");
  await press("Shift+Tab", "Shift+Tab");
  is(at(), "sizes:0", "Shift+Tab into a group without a choice");
  is(`${chosen("sizes")} ${text("size")} ${text("asked")}`, "-1 size 0 asked 0", "coming by is not choosing");
  // Space and the arrows choose, round the ends, with one message each.
  await press("Space");
  is(`${chosen("sizes")} ${text("size")}`, "0 size 1", "Space chooses");
  await press("Space");
  is(text("size"), "size 1", "Space on what is chosen already is no news");
  await press("ArrowDown");
  is(`${at()} ${chosen("sizes")}`, "sizes:1 1", "ArrowDown");
  await press("ArrowRight", "ArrowDown");
  is(`${at()} ${chosen("sizes")} ${text("size")}`, "sizes:0 0 size 4", "round the end");
  await press("ArrowUp", "ArrowLeft");
  is(`${at()} ${chosen("sizes")} ${text("size")}`, "sizes:1 1 size 6", "and back");
  is(`${text("keys")} ${text("outer")}`, "keys 0 outer 0", "no other handler hears of these keys");
  is(`${chosen("locked")} ${chosen("twins")}`, "1 0", "the other groups stay as they are");
  is(await tree(), "[Size] -Small *Medium -Large 大大 [Locked] -One *Two [Twins] *A -A too -B", "the accessibility tree after a choice");
  await press("Enter");
  is(`${text("outer")} ${text("size")}`, "outer 1 size 6", "Enter goes on to Events.onKey");
  // A click on the label of an option.
  options("sizes")[2].closest("label").querySelector(".punk-text").click();
  is(`${chosen("sizes")} ${text("size")}`, "2 size 7", "a click on a label");
  options("sizes")[2].click();
  is(text("size"), "size 7", "a click on what is chosen already is no news");
  // The model decides: an app that ignores the choice keeps the mark where it was.
  await press("Tab", "ArrowLeft");
  is(`${at()} ${chosen("locked")} ${text("asked")}`, "locked:0 1 asked 1", "an ignored arrow");
  await press("Space");
  is(`${chosen("locked")} ${text("asked")}`, "1 asked 2", "an ignored Space");
  options("locked")[0].click();
  is(`${chosen("locked")} ${text("asked")}`, "1 asked 3", "an ignored click");
  // From an option that isn't chosen, Tab leaves the group, and comes back at the chosen one.
  await press("Tab");
  is(at(), "twins:0", "Tab out of a group");
  await press("Shift+Tab");
  is(at(), "locked:1", "Shift+Tab back into it");
  // Options with the same value are one choice: the first is marked.
  await press("Tab", "ArrowRight");
  is(`${at()} ${chosen("twins")} ${text("twin")}`, "twins:1 0 twin 0", "the same value again");
  await press("Space");
  options("twins")[1].click();
  is(`${chosen("twins")} ${text("twin")}`, "0 twin 0", "choosing the same value again");
  await press("ArrowRight", "ArrowLeft");
  is(`${at()} ${chosen("twins")} ${text("twin")}`, "twins:1 0 twin 2", "and away and back");
  // The group changes: focus stays, or goes to the chosen option, or the first.
  await press("Shift+Tab", "Shift+Tab");
  is(at(), "sizes:2", "back in the first group");
  await press("f");
  is(`${at()} ${chosen("sizes")}`, "sizes:0 -1", "the option with the focus is gone");
  await press("ArrowDown", "n");
  is(`${at()} ${chosen("sizes")}`, "sizes:1 -1", "nothing chosen any more");
  // A dialog: the group behind it is out of reach, and gets the focus back.
  await press("Space", "d");
  is(at(), "answer:1", "the dialog takes the focus at its chosen option");
  await press("Tab");
  is(at(), "answer:1", "one stop in the dialog");
  await press("ArrowDown");
  is(`${at()} ${chosen("answer")} ${chosen("sizes")}`, "answer:0 0 1", "an arrow in the dialog");
  await press("Escape");
  is(at(), "sizes:1", "focus returns to the group");
  // Cmd.focus on a group, and an empty one.
  await press("g");
  is(at(), "twins:0", "Cmd.focus goes to the chosen option");
  await press("Shift+Tab", "Shift+Tab", "e");
  is(at(), "locked:1", "an empty group is no stop");
  is($("sizes").textContent, "Size", "an empty group keeps its label");
  is(await tree(), "[Size] [Locked] -One *Two [Twins] *A -A too -B", "the accessibility tree at the end");
  // A second app on the page has groups of its own.
  const other = document.createElement("div");
  document.body.append(other);
  await start(fetch("ui-radio.wasm"), other);
  is([...root.querySelectorAll(":checked")].length, 2, "another app doesn't take the marks away");
  app.stop();
}

async function region() {
  const warnings = [];
  const { warn } = console;
  console.warn = (...args) => warnings.push(args.join(" "));
  await start(fetch("ui-region.wasm"), document.getElementById("app"));
  const is = (got, want, what) => expect(got === want, `${what}: ${got}, not ${want}`);
  const says = (id) => ["role", "aria-level", "aria-label", "aria-pressed", "aria-current"]
    .filter((name) => $(id).hasAttribute(name)).map((name) => `${name}=${$(id).getAttribute(name)}`).join(" ");
  const hostile = '"><img src=x onerror=alert(1)> role=button';
  const steps = () => [1, 2, 3].map((n) => $(`step${n}`).getAttribute("aria-current") ?? "-").join(" ");
  // What a screen reader gets: the parts, the headings with their level, the buttons with their state.
  const parts = ["navigation", "main", "complementary", "contentinfo", "heading", "button", "link"];
  const tree = async () => (await accessible()).filter((n) => parts.includes(n.role)).map((n) => {
    const state = n.pressed === null ? "" : n.pressed === "true" ? " on" : " off";
    return `${n.role}${n.level ?? ""}[${n.name}]${state}`;
  });
  const all = [
    "navigation[Steps]", "link[Cart]", "link[Address]", "link[支付]",
    "main[]", "heading1[Your order]", "button[Bold] off", "button[Locked] on", "button[Close]", "heading3[Notes for us]",
    `complementary[${hostile}]`, "contentinfo[]", "button[Plain]", "heading2[Light]", "link[Cart]",
  ];
  is((await tree()).join(), all.join(), "the accessibility tree");
  const elements = () => ["steps", "main", "title", "aside", "footer", "bold", "step1"].map((id) => $(id));
  const before = elements();
  is(says("bold"), "aria-pressed=false", "a button that is off");
  is(says("locked"), "aria-pressed=true", "of two states the last counts, also without onPress");
  is(says("icon"), "aria-label=Close", "a button that isn't one to switch");
  is(says("footer"), "role=contentinfo", "of two regions the last counts");
  is(says("aside"), `role=complementary aria-label=${hostile}`, "a name is text");
  is(document.querySelectorAll("img").length, 0, "no markup from a name");
  is(steps(), "step - -", "the current step");
  // A press: the app changes the state, and the focus stays.
  $("bold").focus();
  await press("Space");
  is(`${says("bold")} ${$("msgs").textContent}`, "aria-pressed=true bold 1", "Space switches it on");
  await press("Enter");
  is(`${says("bold")} ${$("msgs").textContent}`, "aria-pressed=false bold 2", "Enter switches it off");
  $("locked").click();
  is(`${says("locked")} ${$("msgs").textContent}`, "aria-pressed=true bold 2", "without onPress a click does nothing");
  await press("s");
  is(steps(), "- step -", "the next step");
  await press("s", "x");
  is(steps(), "- - -", "no current step");
  // Levels outside 1 to 6 stay within them.
  await press("h");
  is(says("title"), "role=heading aria-level=4", "a level from the model");
  await press("h", "h");
  is(says("title"), "role=heading aria-level=6", "at most 6");
  await press("l", "l", "l", "l");
  is(says("title"), "role=heading aria-level=1", "at least 1");
  // Taken away on the same elements, nothing stays behind.
  await press("t", "r");
  is(["steps", "main", "title", "sub", "aside", "footer", "bold", "locked", "icon"].map(says).join(""), "", "nothing left");
  is((await tree()).join(), "link[Cart],link[Address],link[支付],button[Bold],button[Locked],button[✕],button[Plain],heading2[Light],link[Cart]", "the accessibility tree without them");
  expect(elements().every((el, k) => el === before[k]), "the elements stay the same");
  is(document.activeElement, $("bold"), "and so does the focus");
  await press("t", "r");
  is(says("aside"), `role=complementary aria-label=${hostile}`, "and back again");
  is(says("bold"), "aria-pressed=false", "the state too");
  // On an element they say nothing about, they are left out, with one warning each.
  const input = $("name");
  is(["name", "plain"].map(says).join(""), "", "left out");
  is(says("light"), "role=heading aria-level=2", "a state on a heading is left out, the heading stays");
  is(input.labels[0].textContent, "Name", "an input keeps its label");
  expect((await accessible()).some((n) => n.role === "radiogroup" && n.name === "Size"), "a radio group keeps its name");
  is($("inline").getAttribute("aria-current"), "step", "a link in a paragraph");
  is(warnings.filter((w) => w.includes("says nothing about")).length, 4, "one warning for each attribute");
  is(warnings.length, 4, "no other warnings");
  console.warn = warn;
}

async function inputs() {
  const root = document.getElementById("app");
  await start(fetch("ui-inputs.wasm"), root);
  const count = () => shown(root, /^-?[0-9]+$/);
  const keys = () => shown(root, /^Keys: /);
  expect(focused() === "plus", `Cmd.focus at init focuses plus, not ${focused()}`);
  // Enter and Space press the focused button; other keys go on to Sub.onKey.
  await press("Enter");
  expect(count() === "4", `Enter presses +: ${count()}`);
  await press("Space");
  expect(count() === "5", `Space presses +: ${count()}`);
  await press("x");
  expect(keys() === "Keys: 1", `x goes to Sub.onKey: ${keys()}`);
  // Tab moves focus in tree order.
  await press("Tab");
  expect(document.activeElement?.type === "checkbox", "Tab goes to the checkbox");
  await press("Tab");
  expect(focused() === "search", `then to the text input: ${focused()}`);
  await press("Shift+Tab", "Shift+Tab");
  expect(focused() === "plus", `Shift+Tab goes back: ${focused()}`);
  // A text input edits where it is; typing doesn't reach Sub.onKey.
  await press("/");
  expect(focused() === "search", `/ focuses the input through Cmd.focus: ${focused()}`);
  await typed("hello");
  await press("ArrowLeft", "ArrowLeft", "Backspace");
  expect($("search").value === "helo", `editing in the input: ${$("search").value}`);
  expect(keys() === "Keys: 1", `typing doesn't go to Sub.onKey: ${keys()}`);
  // Esc is the input's own Events.onKey: it clears the text.
  await press("Escape");
  expect($("search").value === "", `Esc clears the input: ${$("search").value}`);
  // inFront with buttons is a dialog: focus goes in, Tab stays in, the rest is inert.
  await press("Shift+Tab", "Shift+Tab");
  expect(focused() === "plus", `back on plus: ${focused()}`);
  await press("Ctrl+d");
  expect(focused() === "dlg-no", `the dialog takes focus: ${focused()}`);
  expect($("plus").closest("[inert]") !== null, "the page behind the dialog is inert");
  await press("Tab");
  expect(focused() === "dlg-yes", `Tab in the dialog: ${focused()}`);
  await press("Tab");
  expect(focused() === "dlg-no", `Tab goes round in the dialog: ${focused()}`);
  await press("Shift+Tab");
  expect(focused() === "dlg-yes", `Shift+Tab goes round too: ${focused()}`);
  await press("x");
  expect(keys() === "Keys: 1", `the app ignores x while the dialog is open: ${keys()}`);
  // Esc closes it and focus returns to plus.
  await press("Escape");
  expect(focused() === "plus", `focus returns to plus: ${focused()}`);
  expect(root.querySelector("[inert]") === null, "nothing is inert after the dialog");
  // From the text input, with text in it: Esc in the dialog doesn't clear it.
  await press("/");
  await typed("abc");
  await press("Ctrl+d");
  expect(focused() === "dlg-no", `the dialog takes focus from the input: ${focused()}`);
  await press("Escape");
  expect(focused() === "search" && $("search").value === "abc", `focus and text return: ${focused()} ${$("search").value}`);
  await typed("!");
  expect($("search").value === "abc!", `typing goes on: ${$("search").value}`);
  // Rows added behind the dialog keep focus where it is.
  const before = Number(count());
  await press("Ctrl+d", "Tab", "r", "r");
  expect(focused() === "dlg-yes", `rows behind the dialog keep its focus: ${focused()}`);
  await press("Enter");
  expect(Number(count()) === before + 10, `Enter on Yes confirms: ${count()}`);
  expect(focused() === "search", `focus returns to the input: ${focused()}`);
}

async function nestedEdit() {
  const root = document.getElementById("app");
  await start(fetch("ui-nested-edit.wasm"), root);
  // #338's form, edited five times with long strings, through real keys.
  for (let n = 1; n <= 5; n += 1) {
    const title = `Dune Book Title Runtime String Number ${n}!`;
    await press("e");
    expect(focused() === "edit-title", `e opens the form on its title (${n}): ${focused()}`);
    await press("Ctrl+u");
    await typed(`Title ${n}`);
    await press("ArrowDown");
    expect(focused() === "edit-author", `Down goes to the author (${n}): ${focused()}`);
    await press("Ctrl+u");
    await typed(`Author ${n}`);
    await press("Ctrl+e");
    expect(root.textContent.includes("Save failed: runtime error message exceeding twenty four bytes."), `Ctrl+e shows the error (${n})`);
    await press("Ctrl+s");
    await press("Escape");
    expect(shown(root, /^status=/).startsWith(`status=saving:b${n}|${title}|Title ${n}|Author ${n}|`), `saved (${n}): ${shown(root, /^status=/)}`);
    expect(focused() === "", `Esc blurs (${n}): ${focused()}`);
  }
}

async function layout() {
  const root = document.getElementById("app");
  await start(fetch("ui-layout.wasm"), root);
  expect(root.querySelector(".punk-error") === null, `the layout fixture draws: ${root.querySelector(".punk-error")?.textContent}`);
  const r = (id) => $(id).getBoundingClientRect();
  // A fill child takes what its px sibling and the spacing leave.
  near(r("fill-a").width, 80, "px 80");
  near(r("fill-b").left - r("fill-a").right, 16, "spacing 16");
  near(r("fill-b").right, r("fill-row").right, "fill takes the rest");
  // fillPortion 1 and 3 share the width one to three.
  near(r("portion-3").width, 3 * r("portion-1").width, "fillPortion 1 : 3");
  near(r("portion-1").width + r("portion-3").width, r("portion-row").width, "portions fill the row");
  // centerX: the same room on the left and the right.
  near(r("center").left - r("center-box").left, r("center-box").right - r("center").right, "centerX");
  near(r("center").width, 160, "px 160");
  // alignRight: the right edges meet.
  near(r("right").right, r("right-box").right, "alignRight");
  // Padding is inside the box.
  near(r("pad").left - r("pad-box").left, 16, "padding left");
  near(r("pad-box").right - r("pad").right, 16, "padding right");
  near(r("pad").top - r("pad-box").top, 16, "padding top");
  // maximum and minimum bound a length.
  near(r("max").width, 80, "maximum 80 fill");
  near(r("min").width, 160, "minimum 160 shrink");
  // In a column of a fixed height, the fill child takes the rest.
  near(r("col").height, 96, "px 96");
  near(r("col-a").height, 32, "px 32");
  near(r("col-b").height, 64, "fill height");
  // A shrinking text is as wide as it is; a narrow paragraph wraps.
  expect(r("shrink").width < r("root").width / 2, "shrink is as wide as its text");
  const line = r("shrink").height;
  expect(r("wrap").height > 1.5 * line, `the paragraph wraps: ${r("wrap").height} for a line of ${line}`);
  // Table: a px column is fixed, fillPortion columns share the rest 1 : 2.
  near(r("tc-hdr-p").width, 80, "table px column");
  near(r("tc-hdr-f2").width, 2 * r("tc-hdr-f1").width, "table fillPortion 1 : 2");
  expect(r("tc-hdr-s").width >= r("tc-s-12345").width - 1, "a shrink column is as wide as its widest cell");
  near(r("tc-s-6").left, r("tc-hdr-s").left, "table cells line up with their header");
  // A wide cell stays in its column.
  expect(r("tw-hdr-1").left >= r("tw-hdr-0").right, "wide text doesn't push the next column");
  // scrollbarY with inView: the row is scrolled into sight, the box keeps its height.
  near(r("table-scroll").height, 64, "scrollbarY box height");
  expect(r("ts-r5").bottom <= r("table-scroll").bottom + 1, "inView scrolls the row into sight");
  // inFront without anything focusable is not a dialog: nothing is inert.
  expect(root.querySelector("[inert]") === null, "a plain inFront makes nothing inert");
  const dlg = r("ov-dlg");
  const box = r("table-overlay");
  expect(dlg.width <= 201, `maximum 200 on the overlay: ${dlg.width}`);
  near(dlg.left - box.left, box.right - dlg.right, "the overlay is centered");
}

/**
 * A root with `height fill` (#605): grows with long content (direct, through
 * nested `height fill` columns, or with a fixed-height `scrollbarY` widget in
 * the middle) so a root background covers the whole page, fills at least the
 * window when short, and keeps a bounded window height when an unbroken
 * vertical `height fill` chain leads to `scrollbarY` so the list still scrolls.
 */
async function rootHeight() {
  const root = document.getElementById("app");
  await start(fetch("root-height.wasm"), root);
  expect(root.querySelector(".punk-error") === null, `root-height draws: ${root.querySelector(".punk-error")?.textContent}`);
  const win = window.innerHeight;
  const r = (id) => $(id).getBoundingClientRect();

  // 1. Long page with background on root: grows past the window and covers the last row.
  expect(getComputedStyle($("root")).backgroundColor === "rgb(20, 24, 32)", `root background: ${getComputedStyle($("root")).backgroundColor}`);
  expect(r("root").height > win + 100, `long page root grows past window: ${r("root").height} vs ${win}`);
  expect(r("root").bottom >= r("last-row").bottom - 1, `long page root covers last row: root bottom ${r("root").bottom} < last-row bottom ${r("last-row").bottom}`);

  // 2. Nested `height fill` inside the root: still grows to cover all rows and footer.
  $("mode-nested").click();
  await until(() => $("footer") !== null && $("inner") !== null);
  expect(r("root").height > win + 100, `nested fill root grows past window: ${r("root").height} vs ${win}`);
  expect(r("root").bottom >= r("footer").bottom - 1, `nested fill root covers footer: root bottom ${r("root").bottom} < footer bottom ${r("footer").bottom}`);

  // 3. Short page: fills at least the window height, and alignBottom sits at the bottom.
  $("mode-short").click();
  await until(() => $("last-row") === null && $("footer") !== null);
  near(r("root").height, win, "short page root fills window height");
  near(r("footer").bottom, r("root").bottom, "short page alignBottom footer sits at bottom");

  // 4. List with scrollbarY inside a filling root: root stays bounded and list scrolls.
  $("mode-scroll").click();
  await until(() => $("scroll") !== null);
  near(r("root").height, win, "scrollbarY root keeps window height");
  const scroll = $("scroll");
  expect(scroll.clientHeight > 100 && scroll.clientHeight < win, `scroll box bounded inside window: ${scroll.clientHeight} vs ${win}`);
  expect(scroll.scrollHeight > scroll.clientHeight + 100, `scroll box overflows: scrollHeight ${scroll.scrollHeight} vs clientHeight ${scroll.clientHeight}`);
  scroll.scrollTop = 200;
  expect(scroll.scrollTop >= 199, `scroll box scrolls: scrollTop=${scroll.scrollTop}`);

  // 5. Long page with a bounded `px 200, scrollbarY` widget in the middle:
  //    the page root still grows past the window, and the widget still scrolls.
  $("mode-widget").click();
  await until(() => $("picker") !== null && $("last-row") !== null);
  expect(r("root").height > win + 100, `scroll widget page root grows past window: ${r("root").height} vs ${win}`);
  expect(r("root").bottom >= r("last-row").bottom - 1, `scroll widget page root covers last row: ${r("root").bottom} vs ${r("last-row").bottom}`);
  const picker = $("picker");
  near(picker.getBoundingClientRect().height, 200, "scroll widget keeps px 200 height");
  expect(picker.scrollHeight > picker.clientHeight + 100, `scroll widget overflows: scrollHeight ${picker.scrollHeight} vs clientHeight ${picker.clientHeight}`);
  picker.scrollTop = 120;
  expect(picker.scrollTop >= 119, `scroll widget scrolls: scrollTop=${picker.scrollTop}`);

  // 6. Switching back to a non-scrolling long page restores root growth.
  $("mode-long").click();
  await until(() => $("picker") === null && $("scroll") === null && $("last-row") !== null);
  expect(r("root").height > win + 100, `returning to long page grows past window: ${r("root").height} vs ${win}`);
  expect(r("root").bottom >= r("last-row").bottom - 1, `returning to long page covers last row: ${r("root").bottom} vs ${r("last-row").bottom}`);
}

const suite = new URLSearchParams(location.search).get("suite") ?? "basic";
try {
  if (suite === "basic") {
    await counter();
    await hostile();
    await inputSizes();
    frames();
  } else if (suite === "inputs") {
    await inputs();
  } else if (suite === "radio") {
    await radio();
  } else if (suite === "region") {
    await region();
  } else if (suite === "nested-edit") {
    await nestedEdit();
  } else if (suite === "form") {
    await form();
  } else if (suite === "dialogs") {
    await dialogs();
  } else if (suite === "reorder") {
    await reorder();
  } else if (suite === "layout") {
    await layout();
  } else if (suite === "viewport") {
    await viewportSuite();
  } else if (suite === "nav") {
    await nav();
  } else if (suite === "time") {
    await time();
  } else if (suite === "text-inputs") {
    await textInputs();
  } else if (suite === "styling") {
    await styling();
  } else if (suite === "storage") {
    await storageSuite();
  } else if (suite === "clipboard") {
    await clipboardSuite();
  } else if (suite === "bookshelf") {
    await bookshelf();
  } else if (suite === "http") {
    await http();
  } else if (suite === "markdown") {
    await markdown();
  } else if (suite === "fonts") {
    await fonts();
  } else if (suite === "links") {
    await links();
  } else if (suite === "root-height") {
    await rootHeight();
  } else {
    failures.push(`no suite ${suite}`);
  }
} catch (e) {
  failures.push(`threw: ${e.stack ?? e}`);
}
for (const v of violations) failures.push(`CSP violation: ${v}`);
document.getElementById("verdict").textContent = failures.length === 0 ? "PASS" : `FAIL\n${failures.join("\n")}`;
