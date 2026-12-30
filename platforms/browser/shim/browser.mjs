// The DOM shim of punk's `browser` platform (ADR 0007, ADR 0027, #297).
//
// It runs a punk app built for the browser (`punk build` writes app.wasm and
// copies this file next to it) and draws the app's `Element` view into the
// page:
//
//     import { start } from "./browser.mjs";
//     await start(fetch("app.wasm"), document.getElementById("app"));
//
// The shim is fixed: the app can't add markup, script or CSS. Text goes into
// the DOM only through `textContent` and an input's `value`; attributes are
// typed numbers, written through `style.setProperty` and DOM properties; an
// `Element.id` becomes `punk-app-<name>`; listeners are added with
// `addEventListener`. So the page needs no `unsafe-inline` in its CSP.
//
// After every step the app sends a whole frame (ADR 0027's wire format,
// version 6). The shim checks it (version, bounds, shape) and draws nothing
// of a frame it refuses: it shows an error box instead, and the app keeps
// running. A crash in the app (an integer overflow, out of memory) stops
// it: the error box says why.

/** The version of the module contract this shim speaks. */
export const ABI = 1;
/** The frame format version it reads (`Element.format_version`). */
export const VERSION = 6;
export const MAX_NODES = 65536;
export const MAX_ATTRS = 64;
export const MAX_TEXT = 64 * 1024;
export const MAX_DEPTH = 256;
/** The largest input the shim hands the app (an input's text). */
const MAX_INPUT = 1024 * 1024;
/** The largest request or response body (ADR 0030). */
export const MAX_BODY = 16 * 1024 * 1024;
/** Room for the head of an answer (`headOf`): browsers stop at about 256 KiB of headers. */
const MAX_HEAD = 1024 * 1024;
/** The most requests on their way at once (ADR 0030). */
export const MAX_REQUESTS = 64;
/** The most headers of one request. */
const MAX_HEADERS = 64;
/** Storage's caps (ADR 0030): a key, a value, and all of an app's keys and values, in UTF-8 bytes. */
export const MAX_KEY = 256;
export const MAX_VALUE = 64 * 1024;
export const MAX_STORED = 1024 * 1024;
/** A request's timeout when the app gives none, in milliseconds. */
const DEFAULT_TIMEOUT = 30000;

/**
 * The request headers the Fetch standard forbids
 * (https://fetch.spec.whatwg.org/#forbidden-request-header): the shim
 * refuses them before sending, so the browser never drops one silently.
 */
const FORBIDDEN_HEADERS = new Set([
  "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
  "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive",
  "origin", "referer", "set-cookie", "te", "trailer", "transfer-encoding", "upgrade", "via",
  "x-http-method", "x-http-method-override", "x-method-override",
]);
const FORBIDDEN_METHODS = new Set(["CONNECT", "TRACE", "TRACK"]);
const TOKEN = /^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/;

/** How a request ended, as `Http.result` in `Http.roc` reads it. */
const OUTCOME = Object.freeze({ OK: 0, BAD_URL: 1, NOT_ALLOWED: 2, TIMEOUT: 3, NETWORK: 4, BAD_STATUS: 5, BAD_BODY: 6 });
const EXPORTS = ["memory", "punk_abi", "punk_input", "punk_init", "punk_step", "punk_output_len", "punk_release", "punk_live"];

/** Node kinds (`Element.frame`). */
export const KIND = Object.freeze({
  NONE: 0, EL: 1, ROW: 2, COLUMN: 3, PARAGRAPH: 4, TEXT: 5,
  BUTTON: 6, INPUT: 7, CHECKBOX: 8, TABLE: 9, NEARBY: 10, WRAPPED_ROW: 11,
  LINK: 12, IMAGE: 13, RADIO_GROUP: 14, RADIO_OPTION: 15,
});

/** Attribute tags (`platforms/tui/host/src/frame.rs`). */
export const TAG = Object.freeze({
  WIDTH: 1, HEIGHT: 2, PADDING: 7, SPACING: 8, ALIGN_X: 9, ALIGN_Y: 10,
  SCROLL_Y: 11, IN_VIEW: 12, ID: 13, NEARBY: 14, ALPHA: 15, POINTER: 16, CLIP: 17,
  BOLD: 20, ITALIC: 21, UNDERLINE: 22, STRIKE: 23, FONT_COLOR: 24,
  FONT_SIZE: 25, FONT_FAMILY: 26, TEXT_ALIGN: 27, LETTER_SPACING: 28, WORD_SPACING: 29,
  BACKGROUND: 30,
  BORDER_WIDTH: 40, BORDER_COLOR: 41, ROUNDED: 42, TITLE: 43,
  BORDER_EACH: 44, BORDER_STYLE: 45, SHADOW: 46, STATE: 18,
  ON_CLICK: 50, ON_KEY: 51, ON_FOCUS: 52, ON_LOSE_FOCUS: 53,
  ON_CHANGE: 60, CHECKED: 62, ON_TOGGLE: 63, LABEL: 64, INPUT: 65, INPUT_MODE: 66,
  URL: 67, SRC: 68, DESCRIPTION: 69, RADIO: 70, ON_SELECT: 71,
  PRESSED: 72, CURRENT: 73, REGION: 74, NAME: 75,
});

/** What a call into the app is about (`step_for_host` in `main.roc`). */
const STEP = Object.freeze({ EVENT: 1, KEY: 2, TICK: 3, REPLY: 4, FRAGMENT: 5, SIZE: 6 });

/** Key codes as the app reads them (`Browser.key_from_host`). */
const KEYS = new Map([
  ["Enter", 1], ["Escape", 2], ["Backspace", 3], ["Delete", 4], ["Tab", 5],
  ["ArrowUp", 7], ["ArrowDown", 8], ["ArrowLeft", 9], ["ArrowRight", 10],
  ["Home", 11], ["End", 12], ["PageUp", 13], ["PageDown", 14], ["Insert", 15],
]);

/** Keys a focused text input uses itself. */
const EDITING = new Set([3, 4, 9, 10, 11, 12]);

/** CSS generic families: written as keywords, every other name as a quoted string. */
const GENERIC = new Set(["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui",
  "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji", "math", "fangsong"]);

/** How many radio groups this page has made: the browser ties radio buttons with one name together, also those of two apps. */
let radioGroups = 0;

/** The prefix of every id the app names, so it can't reach the shim's own elements. */
export const ID_PREFIX = "punk-app-";
const ID_NAME = /^[A-Za-z0-9_-]{1,64}$/;

/** A crash in the app, or a module the shim refuses. */
export class PunkError extends Error {
  constructor(message, kind) {
    super(message);
    this.name = "PunkError";
    /** "crash", "trap" or "load". */
    this.kind = kind;
  }
}

/**
 * Starts the app in `source` (a URL, a `fetch` promise or Response, bytes, or
 * a compiled WebAssembly.Module) inside the element `root`, and returns a
 * handle: `{ stop(), live() }`.
 *
 * `options.allow` lists the origins the app's requests may go to, as
 * `[capabilities.http] allow` in `punk.toml` (`"self"` for the page's own);
 * `punk build` writes them into start.mjs. Without it, every request is
 * refused. `options.links`, `options.mailto` and `options.images` are
 * `[capabilities.links]` and `[capabilities.images]` (ADR 0027, amendment
 * "links and images"): without them, a link goes only to the page's own
 * site and an image comes only from its assets. `options.clipboard` is
 * `clipboard = true`: without it, nothing goes to the clipboard.
 */
export async function start(source, root, options = {}) {
  const module = await compile(await source);
  check(module);
  return run(module, root, options);
}

async function compile(source) {
  if (source instanceof WebAssembly.Module) return source;
  if (typeof Response !== "undefined" && source instanceof Response) {
    return WebAssembly.compile(await source.arrayBuffer());
  }
  if (typeof source === "string" || source instanceof URL) return compile(await fetch(source));
  return WebAssembly.compile(source);
}

function check(module) {
  const imports = WebAssembly.Module.imports(module);
  const extra = imports.filter((i) => !(i.module === "env" && i.name === "punk_error" && i.kind === "function"));
  if (extra.length > 0 || imports.length !== 1) {
    const names = extra.map((i) => `${i.module}.${i.name}`).join(", ");
    throw new PunkError(`not a punk browser app: it must import only env.punk_error${names ? `, and it imports ${names}` : ""}`, "load");
  }
  const exports = new Set(WebAssembly.Module.exports(module).map((e) => e.name));
  const missing = EXPORTS.filter((name) => !exports.has(name));
  if (missing.length > 0) throw new PunkError(`not a punk browser app: it doesn't export ${missing.join(", ")}`, "load");
}

function run(module, root, options) {
  const encoder = new TextEncoder();
  const lenient = new TextDecoder("utf-8");
  let crash = null;
  let x = null;
  x = new WebAssembly.Instance(module, {
    env: {
      punk_error(at, len) {
        crash = lenient.decode(new Uint8Array(x.memory.buffer, at, len));
      },
    },
  }).exports;
  const abi = x.punk_abi();
  if (abi !== ABI) {
    throw new PunkError(`this app speaks contract version ${abi}, and this shim version ${ABI}: rebuild it with the punk of this shim`, "load");
  }

  const doc = root.ownerDocument;
  const page = new Page(root, (handler, text, checked) => send(STEP.EVENT, `${frame} ${handler} ${checked ? 1 : 0}`, text));
  const timers = new Map();
  const http = requests(doc.defaultView, options.allow ?? [], (id, outcome, status, head, body) => send(STEP.REPLY, `${id} ${outcome} ${status}`, `${head}\n\n${body}`));
  page.request = (arg) => http.start(arg);
  const store = storage(doc.defaultView, options.storage ?? null, (id, outcome, body) => send(STEP.REPLY, `${id} ${outcome} 0`, body));
  page.store = store;
  page.clipboard = clipboard(doc.defaultView, options.clipboard === true, (id, outcome) => {
    if (!stopped) send(STEP.REPLY, `${id} ${outcome} 0`, "");
  });
  page.urls = { links: options.links ?? [], mailto: options.mailto === true, images: options.images ?? [] };
  // `Time.here` (#365): the page's zone, answered after the step that asked.
  page.zone = (arg) => {
    const id = /^\d+/.exec(arg);
    if (id === null) return;
    const text = zoneText(doc.defaultView.Date);
    doc.defaultView.setTimeout(() => {
      if (!stopped) send(STEP.REPLY, `${Number(id[0])} 0 0`, text);
    }, 0);
  };
  const nav = fragments(doc.defaultView, (fragment) => send(STEP.FRAGMENT, "0", fragment));
  page.nav = nav;
  const size = viewport(doc.defaultView, (width, height) => send(STEP.SIZE, `${width} ${height}`, ""));
  let frame = 0;
  let keys = false;
  let stopped = false;

  function call(kind, head, text) {
    if (stopped) return null;
    crash = null;
    try {
      let at;
      if (kind === 0) {
        at = x.punk_init();
      } else {
        const input = encoder.encode(`${head}\n${text ?? ""}`);
        if (input.length > (kind === STEP.REPLY ? MAX_BODY + MAX_HEAD : MAX_INPUT)) return null;
        const to = x.punk_input(input.length);
        if (input.length > 0) new Uint8Array(x.memory.buffer, to, input.length).set(input);
        at = x.punk_step(kind);
      }
      // Copied out before anything else: a call may grow (and move) the memory.
      const out = new Uint8Array(x.memory.buffer, at, x.punk_output_len()).slice();
      x.punk_release();
      return out;
    } catch (e) {
      stop();
      const message = crash ?? (e instanceof Error ? e.message : String(e));
      page.error(`The app stopped: ${message}`);
      return null;
    }
  }

  function apply(out) {
    if (out === null) return null;
    let step;
    try {
      step = read(out);
    } catch (e) {
      page.error(`The app sent a frame the page can't read: ${e.message}`);
      return null;
    }
    frame = step.frame;
    keys = step.keys;
    const problem = step.version !== VERSION
      ? `the frame has format version ${step.version}, this page reads ${VERSION}`
      : null;
    let tree = null;
    if (problem === null) {
      try {
        tree = build(step.nodes, step.attrs);
      } catch (e) {
        page.error(`The app's view can't be drawn: ${e.message}`);
      }
    } else {
      page.error(`The app's view can't be drawn: ${problem}`);
    }
    if (tree !== null) page.draw(tree);
    for (const cmd of step.cmds) page.command(cmd);
    syncTimers(step.timers);
    nav.listen(step.nav);
    size.listen(step.size);
    return step;
  }

  function send(kind, head, text) {
    return apply(call(kind, head, text));
  }

  function syncTimers(wanted) {
    for (const [ms, id] of timers) {
      if (!wanted.includes(ms)) {
        clearInterval(id);
        timers.delete(ms);
      }
    }
    for (const ms of wanted) {
      if (!timers.has(ms)) timers.set(ms, setInterval(() => send(STEP.TICK, `${ms} ${Date.now()}`, ""), ms));
    }
  }

  function onKey(event) {
    if (stopped || event.isComposing) return;
    const key = describe(event);
    if (key === null) return;
    const target = event.target instanceof doc.defaultView.Element && root.contains(event.target) ? event.target : null;
    const owner = target === null ? null : page.ownerOf(target);
    // First the focused input: typing and editing in a text input, Enter or
    // Space on a button, Space on a checkbox.
    if (owner !== null) {
      const kind = owner.__punk.kind;
      if (kind === KIND.INPUT && ((key.code === 0 && key.mods === 0) || EDITING.has(key.code))) return;
      // Several lines take Enter, and Up and Down except on the first and the last line.
      if (kind === KIND.INPUT && target instanceof doc.defaultView.HTMLTextAreaElement && key.mods === 0) {
        const before = target.value.slice(0, target.selectionStart);
        const after = target.value.slice(target.selectionEnd);
        if (key.code === 1 || (key.code === 7 && before.includes("\n")) || (key.code === 8 && after.includes("\n"))) return;
      }
      if (kind === KIND.BUTTON && (key.code === 1 || (key.code === 0 && key.text === " "))) return;
      // Enter on a link follows it, as the browser does.
      if (kind === KIND.LINK && key.code === 1 && key.mods === 0 && target.closest("a[href]") === owner) return;
      if (kind === KIND.CHECKBOX && key.code === 0 && key.text === " ") return;
      // The arrows choose in a radio group. Space is the browser's own.
      if (kind === KIND.RADIO_OPTION && !event.ctrlKey && !event.altKey && !event.metaKey) {
        if (key.code >= 7 && key.code <= 10) {
          event.preventDefault();
          page.moveRadio(owner, key.code === 8 || key.code === 10 ? 1 : -1);
          return;
        }
        if (key.code === 0 && key.text === " ") return;
      }
      // Enter or Space on another element with `onClick` is a click.
      if (owner.__punk.click !== null && kind !== KIND.BUTTON && (key.code === 1 || (key.code === 0 && key.text === " " && key.mods === 0))) {
        event.preventDefault();
        send(STEP.EVENT, `${frame} ${owner.__punk.click} 0`, "");
        return;
      }
    }
    // Then `Events.onKey` on the focused element and its ancestors, nearest
    // first, and last `Sub.onKey`.
    const tab = key.code === 5 || key.code === 6;
    if (tab && page.tabInTrap(key.code === 6)) {
      event.preventDefault();
      return;
    }
    const handlers = target === null ? [] : page.keyHandlers(target);
    if (handlers.length === 0 && (!keys || tab)) return;
    const step = send(STEP.KEY, [frame, key.code, key.mods, tab ? 1 : 0, ...handlers].join(" "), key.text);
    if (step !== null && step.used) event.preventDefault();
  }

  function stop() {
    stopped = true;
    http.stop();
    nav.stop();
    size.stop();
    store.stop();
    for (const id of timers.values()) clearInterval(id);
    timers.clear();
    doc.removeEventListener("keydown", onKey);
  }

  doc.addEventListener("keydown", onKey);
  apply(call(0));
  return {
    stop,
    /** How many allocations the app holds between calls, for tests. */
    live: () => x.punk_live(),
  };
}

/**
 * The app's HTTP requests (ADR 0030): each is checked before it is sent
 * (its URL, its origin against `allow`, its method, headers and body, the
 * number on their way), sent without cookies, referrer or cache, with
 * redirects refused, and answered through `reply(id, outcome, status, head,
 * body)` later, never during the step that asked for it.
 */
function requests(win, allow, reply) {
  const origins = new Set(allow.map((o) => (o === "self" ? win.location.origin : o)));
  const flying = new Map();
  let stopped = false;
  const answer = (id, outcome, status, head, body) => {
    flying.delete(id);
    if (!stopped) reply(id, outcome, status, head, body);
  };
  const later = (id, outcome, body) => {
    flying.set(id, null);
    win.setTimeout(() => answer(id, outcome, 0, "", body), 0);
  };

  function start(arg) {
    let r;
    try {
      r = readRequest(arg);
    } catch {
      // Only a broken app sends one; its id can't be read, so nothing waits.
      return;
    }
    if (flying.has(r.id)) return;
    if (flying.size >= MAX_REQUESTS) return later(r.id, OUTCOME.NOT_ALLOWED, "too many requests");
    let url;
    try {
      url = new URL(r.url, win.location.href);
    } catch {
      return later(r.id, OUTCOME.BAD_URL, r.url);
    }
    if (url.protocol !== "https:" && url.protocol !== "http:") return later(r.id, OUTCOME.BAD_URL, r.url);
    if (!origins.has(url.origin)) return later(r.id, OUTCOME.NOT_ALLOWED, `origin ${url.origin}`);
    const method = r.method.toUpperCase();
    if (!TOKEN.test(r.method) || FORBIDDEN_METHODS.has(method)) return later(r.id, OUTCOME.NOT_ALLOWED, `method ${r.method}`);
    const headers = new win.Headers();
    for (const [name, value] of r.headers) {
      const lower = name.toLowerCase();
      if (FORBIDDEN_HEADERS.has(lower) || lower.startsWith("proxy-") || lower.startsWith("sec-")) {
        return later(r.id, OUTCOME.NOT_ALLOWED, `header ${name}`);
      }
      try {
        headers.append(name, value);
      } catch {
        return later(r.id, OUTCOME.NOT_ALLOWED, `header ${name}`);
      }
    }
    if (r.mime !== "" && !headers.has("content-type")) headers.set("content-type", r.mime);
    if (r.bytes > MAX_BODY) return later(r.id, OUTCOME.NOT_ALLOWED, "body over 16 MiB");
    const hasBody = r.bytes > 0 || r.mime !== "";
    if (hasBody && (method === "GET" || method === "HEAD")) return later(r.id, OUTCOME.NOT_ALLOWED, `a ${method} request has no body`);

    const abort = new win.AbortController();
    let timedOut = false;
    const timer = win.setTimeout(() => {
      timedOut = true;
      abort.abort();
    }, r.timeout > 0 ? r.timeout : DEFAULT_TIMEOUT);
    flying.set(r.id, abort);
    const done = (outcome, status, head, body) => {
      win.clearTimeout(timer);
      if (flying.get(r.id) === abort) answer(r.id, outcome, status, head, body);
    };
    win.fetch(url.href, {
      method,
      headers,
      body: hasBody ? r.body : undefined,
      credentials: "omit",
      redirect: "error",
      cache: "no-store",
      referrerPolicy: "no-referrer",
      mode: "cors",
      signal: abort.signal,
    }).then(async (response) => {
      const body = await readBody(response, abort);
      if (body === null) return done(OUTCOME.BAD_BODY, response.status, "", "body over 16 MiB");
      if (body === undefined) return done(OUTCOME.BAD_BODY, response.status, "", "body is not UTF-8 text");
      done(response.ok ? OUTCOME.OK : OUTCOME.BAD_STATUS, response.status, headOf(response), body);
    }).catch(() => done(timedOut ? OUTCOME.TIMEOUT : OUTCOME.NETWORK, 0, "", ""));
  }

  return {
    start,
    stop() {
      stopped = true;
      for (const abort of flying.values()) abort?.abort();
      flying.clear();
    },
  };
}

/**
 * What `Http.metadata` in `Http.roc` reads: the URL, `status ` and the
 * status text, and `name:value` for each header, each on a line. No part
 * can hold a line break (the Fetch standard refuses them), so an empty line
 * ends it. The browser gives the names in lowercase, and leaves out those the
 * page may not see.
 */
function headOf(response) {
  const lines = [response.url, `status ${response.statusText}`];
  for (const [name, value] of response.headers) lines.push(`${name}:${value}`);
  return lines.join("\n");
}

/**
 * A response's body as text: null when it is over MAX_BODY (it is not read
 * further), undefined when it isn't UTF-8.
 */
async function readBody(response, abort) {
  if (response.body === null) return "";
  const reader = response.body.getReader();
  const chunks = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.length;
    if (size > MAX_BODY) {
      abort.abort();
      return null;
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size);
  let at = 0;
  for (const c of chunks) {
    bytes.set(c, at);
    at += c.length;
  }
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return undefined;
  }
}

/**
 * The page's fragment for `Nav` (ADR 0030): `listen(on)` after every step
 * says whether the app listens; when it starts to, it gets the fragment,
 * and while it does, every change (`Nav.push` and `Nav.replace`, the back
 * and forward buttons, a fragment typed into the address bar). The app
 * always gets it after the step that caused it, never during it.
 */
function fragments(win, deliver) {
  let active = false;
  let stopped = false;
  let last = null;
  const current = () => decodeFragment(win.location.hash.replace(/^#/, ""));
  // One delivery at a time: a push and the start in one step send once.
  let queued = false;
  let forced = false;
  const later = (always) => {
    forced ||= always;
    if (queued) return;
    queued = true;
    win.setTimeout(() => {
      queued = false;
      const always_ = forced;
      forced = false;
      if (stopped || !active) return;
      const fragment = current();
      if (!always_ && fragment === last) return;
      last = fragment;
      deliver(fragment);
    }, 0);
  };
  const changed = () => later(false);
  win.addEventListener("popstate", changed);
  win.addEventListener("hashchange", changed);
  return {
    listen(on) {
      if (on && !active) {
        active = true;
        later(true);
      } else if (!on) {
        active = false;
      }
    },
    /** `Nav.push` (6), `Nav.replace` (7), `Nav.back` (8). */
    command(kind, fragment) {
      if (kind === 8) {
        win.history.back();
        return;
      }
      const url = `#${encodeFragment(fragment)}`;
      if (kind === 6) win.history.pushState(null, "", url);
      else win.history.replaceState(null, "", url);
      later(true);
    },
    stop() {
      stopped = true;
      win.removeEventListener("popstate", changed);
      win.removeEventListener("hashchange", changed);
    },
  };
}

/**
 * The size of the window for `Viewport.onResize` (ADR 0030, amendment):
 * `listen(on)` after every step says whether the app listens. When it
 * starts to, it gets the size, and while it does, every other size after
 * the window changed. Always from an animation frame: at most one message
 * per frame, and the first one before the browser paints the app's first
 * frame. A scroll bar that comes or goes is no change of the window: else
 * a layout that needs one only when it is wide would switch for ever.
 */
function viewport(win, deliver) {
  const html = win.document.documentElement;
  let active = false;
  let last = null;
  let queued = null;
  const later = () => {
    queued ??= win.requestAnimationFrame(() => {
      queued = null;
      const { clientWidth: width, clientHeight: height } = html;
      if (!active || (last !== null && last.width === width && last.height === height)) return;
      last = { width, height };
      deliver(width, height);
    });
  };
  const changed = () => {
    if (active) later();
  };
  win.addEventListener("resize", changed);
  return {
    listen(on) {
      if (on && !active) {
        active = true;
        last = null;
        later();
      } else if (!on) {
        active = false;
      }
    },
    stop() {
      active = false;
      win.removeEventListener("resize", changed);
      if (queued !== null) win.cancelAnimationFrame(queued);
    },
  };
}

/**
 * The app's stored values (ADR 0030), in `localStorage` under `prefix`
 * (`punk:<app>:`; null when the app has no `storage = true`, and then
 * nothing is stored). `Storage.get` (11) answers 0 and the value, or 1
 * when there is none or the browser refuses; `Storage.set` (12) answers 0,
 * 1 when a cap is passed, or 2 when the browser refuses; `Storage.remove`
 * (13) doesn't answer. Answers come after the step that asked.
 */
function storage(win, prefix, reply) {
  let stopped = false;
  const encoder = new TextEncoder();
  const size = (text) => encoder.encode(text).length;
  const area = () => {
    try {
      return win.localStorage;
    } catch {
      return null;
    }
  };
  const later = (id, outcome, body) => win.setTimeout(() => {
    if (!stopped) reply(id, outcome, body);
  }, 0);
  /** The bytes the app's keys and values take, without `except`. */
  const stored = (store, except) => {
    let total = 0;
    for (let i = 0; i < store.length; i += 1) {
      const full = store.key(i);
      if (full === null || !full.startsWith(prefix) || full === except) continue;
      total += size(full.slice(prefix.length)) + size(store.getItem(full) ?? "");
    }
    return total;
  };

  function get(id, key) {
    const store = area();
    if (prefix === null || store === null || size(key) > MAX_KEY) return later(id, 1, "");
    try {
      const value = store.getItem(prefix + key);
      return value === null ? later(id, 1, "") : later(id, 0, value);
    } catch {
      return later(id, 1, "");
    }
  }

  function set(id, key, value) {
    const store = area();
    if (prefix === null || store === null) return later(id, 2, "");
    if (size(key) > MAX_KEY || size(value) > MAX_VALUE) return later(id, 1, "");
    try {
      if (stored(store, prefix + key) + size(key) + size(value) > MAX_STORED) return later(id, 1, "");
      store.setItem(prefix + key, value);
      return later(id, 0, "");
    } catch {
      return later(id, 2, "");
    }
  }

  return {
    command(kind, arg) {
      if (kind === 13) {
        if (prefix === null || size(arg) > MAX_KEY) return;
        try {
          area()?.removeItem(prefix + arg);
        } catch {
          // Nothing stored, nothing to remove.
        }
        return;
      }
      let ask;
      try {
        ask = readAsk(arg);
      } catch {
        // An ask that doesn't read still gets its answer, when its id reads.
        const id = /^\d+/.exec(arg);
        if (id !== null) later(Number(id[0]), kind === 12 ? 2 : 1, "");
        return;
      }
      if (kind === 11 && ask.texts.length === 1) get(ask.id, ask.texts[0]);
      else if (kind === 12 && ask.texts.length === 2) set(ask.id, ask.texts[0], ask.texts[1]);
      else later(ask.id, kind === 12 ? 2 : 1, "");
    },
    stop() {
      stopped = true;
    },
  };
}

/**
 * `Clipboard.write` (15; ADR 0030, amendment): puts a text on the clipboard
 * and answers 0, or 1 when the app has no `clipboard = true` or the browser
 * refuses. It runs during the step that asked, so inside the click that the
 * step is about: Safari refuses it any later. Chrome would allow it without a
 * click; the shim doesn't, so a page can't replace what someone copied while
 * they only look at it. The answer comes after the step.
 */
function clipboard(win, allowed, reply) {
  return (arg) => {
    let ask;
    try {
      ask = readAsk(arg);
    } catch {
      return;
    }
    const done = (outcome) => win.setTimeout(() => reply(ask.id, outcome), 0);
    const { clipboard: board, userActivation } = win.navigator;
    if (!allowed || board === undefined || userActivation?.isActive === false || ask.texts.length !== 1) return done(1);
    try {
      board.writeText(ask.texts[0]).then(() => done(0), () => done(1));
    } catch {
      done(1);
    }
  };
}

/**
 * The page's zone as `Time.here` reads it: the offset before 1970 in
 * minutes east of UTC, then `start offset` for each change of it up to
 * 2100, newest first (`start` in minutes since 1970). The browser knows the
 * offset of any moment; the changes are found by looking once a month and
 * searching to the minute between two months that differ.
 */
export function zoneText(DateType) {
  const offsetAt = (minutes) => -new DateType(minutes * 60000).getTimezoneOffset();
  const end = Date.UTC(2100, 0, 1) / 60000;
  const eras = [];
  let at = 0;
  let offset = offsetAt(0);
  const first = offset;
  while (at < end) {
    const next = Math.min(at + 28 * 1440, end);
    const there = offsetAt(next);
    if (there !== offset) {
      // The first minute after `at` with another offset.
      let low = at;
      let high = next;
      while (high - low > 1) {
        const mid = Math.floor((low + high) / 2);
        if (offsetAt(mid) === offset) low = mid;
        else high = mid;
      }
      offset = offsetAt(high);
      eras.push(`${high} ${offset}`);
      at = high;
    } else {
      at = next;
    }
  }
  return [String(first), ...eras.reverse()].join(" ");
}

/** A command that is answered, as `step` in `main.roc` writes it: `id`, then its texts. */
function readAsk(arg) {
  const { int, text, end } = reader(new TextEncoder().encode(arg));
  const id = int();
  const texts = [];
  while (!end()) texts.push(text().t);
  return { id, texts };
}

/** The characters a fragment may hold as they are (RFC 3986): every other one is percent-encoded. */
const FRAGMENT_CHAR = /[A-Za-z0-9\-._~!$&'()*+,;=:@/?]/;

/** `text` as a fragment, so the URL can only ever name a place in this document. */
export function encodeFragment(text) {
  let out = "";
  for (const ch of text) {
    if (FRAGMENT_CHAR.test(ch)) {
      out += ch;
    } else {
      for (const byte of new TextEncoder().encode(ch)) out += `%${byte.toString(16).toUpperCase().padStart(2, "0")}`;
    }
  }
  return out;
}

/** A fragment as text: percent-decoded, or as it is when it doesn't decode. */
export function decodeFragment(fragment) {
  try {
    return decodeURIComponent(fragment);
  } catch {
    return fragment;
  }
}

// Links and images (ADR 0027, amendment "links and images", #364). The
// same rule as `urlTarget` and `urlAllowed` in src/punk/capabilities.zig,
// with the same cases (src/punk/url_cases.json, test/browser/urls.mjs).

/** The longest URL of a link or an image, in UTF-8 bytes. */
export const MAX_URL = 2048;
const URL_REFUSED = /[\x00-\x20\x7f\\<>"'`]/;
const HOST = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$/;
const ASSET_PART = /^[A-Za-z0-9_-][A-Za-z0-9._-]*$/;

/**
 * `scheme://host[:port]` as punk.toml's origins are written (lower case,
 * no default port), or null when it isn't one: no userinfo, wildcard,
 * path or percent sign, so that this is the origin the browser reads.
 */
export function normalizeOrigin(raw) {
  const m = /^(https?):\/\/(.*)$/i.exec(raw);
  if (!m || /[\x00-\x20\x7f-\uffff]/.test(raw)) return null;
  const scheme = m[1].toLowerCase();
  const authority = m[2];
  if (authority === "" || /[/?#@*\\]/.test(authority)) return null;
  let host = authority;
  let port = null;
  if (authority.startsWith("[")) {
    const close = authority.indexOf("]");
    if (close <= 1 || !/^[0-9A-Fa-f:.]+$/.test(authority.slice(1, close))) return null;
    host = authority.slice(0, close + 1);
    const rest = authority.slice(close + 1);
    if (rest !== "") {
      if (rest[0] !== ":") return null;
      port = rest.slice(1);
    }
  } else {
    const colon = authority.indexOf(":");
    if (colon >= 0) {
      host = authority.slice(0, colon);
      port = authority.slice(colon + 1);
    }
    if (!HOST.test(host) || host.startsWith("-") || host.endsWith("-")) return null;
  }
  if (port !== null && !/^[1-9][0-9]{0,4}$/.test(port)) return null;
  const n = port === null ? null : Number(port);
  if (n !== null && n > 65535) return null;
  const lower = host.toLowerCase();
  return n === null || n === (scheme === "https" ? 443 : 80) ? `${scheme}://${lower}` : `${scheme}://${lower}:${n}`;
}

/** The path (up to `?` or `#`) has no `.` or `..` segment and no encoded dot, slash or backslash. */
function pathIsPlain(rest) {
  const end = rest.search(/[?#]/);
  const path = end < 0 ? rest : rest.slice(0, end);
  for (let at = path.indexOf("%"); at >= 0; at = path.indexOf("%", at + 1)) {
    if (at + 2 >= path.length) return false;
    if (["2e", "2f", "5c"].includes(path.slice(at + 1, at + 3).toLowerCase())) return false;
  }
  return !path.split("/").some((part) => part === "." || part === "..");
}

/**
 * Where a link's (`use` "link") or an image's ("image") URL goes, by its
 * form alone: `{ kind: "fragment" | "path" | "asset" | "origin" | "mailto",
 * origin? }`, or null when nothing may have that form.
 */
export function urlTarget(raw, use) {
  if (typeof raw !== "string" || raw === "") return null;
  if (new TextEncoder().encode(raw).length > MAX_URL || URL_REFUSED.test(raw)) return null;
  if (raw[0] === "#") return use === "link" ? { kind: "fragment" } : null;
  const lower = raw.slice(0, 8).toLowerCase();
  if (lower.startsWith("mailto:")) return use === "link" && raw.length > 7 ? { kind: "mailto" } : null;
  if (lower.startsWith("https://") || lower.startsWith("http://")) {
    const after = raw.indexOf("://") + 3;
    const stop = raw.slice(after).search(/[/?#]/);
    const end = stop < 0 ? raw.length : after + stop;
    const origin = normalizeOrigin(raw.slice(0, end));
    if (origin === null || !pathIsPlain(raw.slice(end))) return null;
    return { kind: "origin", origin };
  }
  const stop = raw.search(/[/?#]/);
  if ((stop < 0 ? raw : raw.slice(0, stop)).includes(":")) return null;
  if (raw.startsWith("//") || !pathIsPlain(raw)) return null;
  if (use === "link") return { kind: "path" };
  if (!raw.startsWith("assets/")) return null;
  const file = raw.slice("assets/".length);
  if (file === "" || !file.split("/").every((part) => ASSET_PART.test(part))) return null;
  return { kind: "asset", file };
}

/**
 * The URL a link or an image may have, as the browser resolves it against
 * `base` (the page's address), or null when `policy` (`{ links, mailto,
 * images }` from punk.toml) doesn't allow it. The form is checked as
 * written and as resolved, and what is returned is the resolved `href`,
 * so what was checked is what the browser gets.
 */
export function checkUrl(raw, use, policy, base) {
  const target = urlTarget(raw, use);
  if (target === null) return null;
  const allowed = {
    fragment: use === "link",
    path: use === "link",
    asset: use === "image",
    mailto: use === "link" && policy.mailto === true,
    origin: (use === "link" ? policy.links : policy.images)?.includes(target.origin) === true,
  }[target.kind];
  if (!allowed) return null;
  let url;
  let page;
  try {
    page = new URL(base);
    url = new URL(raw, page);
  } catch {
    return null;
  }
  const same = url.origin === page.origin && url.username === "" && url.password === "";
  const fits = {
    fragment: same && url.pathname === page.pathname && url.search === page.search,
    path: same,
    asset: same,
    mailto: url.protocol === "mailto:",
    origin: url.origin === target.origin && url.username === "" && url.password === "",
  }[target.kind];
  return fits ? url.href : null;
}

/** The key the app gets for a keydown, or null for one it doesn't see (a lone Shift). */
function describe(event) {
  const mods = event.ctrlKey ? 1 : event.altKey ? 2 : 0;
  if (event.key === "Tab") return { code: event.shiftKey ? 6 : 5, mods: 0, text: "" };
  const named = KEYS.get(event.key);
  if (named !== undefined) return { code: named, mods: 0, text: "" };
  const f = /^F([1-9][0-9]?)$/.exec(event.key);
  if (f !== null) return { code: 100 + Number(f[1]), mods: 0, text: "" };
  // One character (a code point, maybe outside the BMP).
  if ([...event.key].length === 1) return { code: 0, mods, text: event.key };
  return null;
}

// --- Reading a step -------------------------------------------------------

/**
 * A step as `encode` in `main.roc` writes it: words separated by one space,
 * texts as `<bytes>:<text>`.
 */
export function read(bytes) {
  const { int, text, word, end } = reader(bytes);
  if (word() !== "punk-browser") throw new Error("not a step of a punk browser app");
  if (int() !== 3) throw new Error("a step of another version");
  const frame = int();
  const version = int();
  const used = int() === 1;
  const nodeCount = int();
  const attrCount = int();
  const cmdCount = int();
  const keys = int() === 1;
  const timerCount = int();
  const nav = int() === 1;
  const size = int() === 1;
  if (nodeCount > MAX_NODES) throw new Error(`the frame has ${nodeCount} nodes, more than ${MAX_NODES}`);
  if (attrCount > MAX_NODES * MAX_ATTRS) throw new Error(`the frame has ${attrCount} attributes, more than ${MAX_NODES * MAX_ATTRS}`);
  const nodes = [];
  for (let k = 0; k < nodeCount; k += 1) {
    const kind = int();
    const size = int();
    const attrs = int();
    const { t, n } = text();
    nodes.push({ kind, size, attrs, text: t, bytes: n });
  }
  const attrs = [];
  for (let k = 0; k < attrCount; k += 1) {
    const tag = int();
    const a = int();
    const b = int();
    const { t, n } = text();
    attrs.push({ tag, a, b, text: t, bytes: n });
  }
  const cmds = [];
  for (let k = 0; k < cmdCount; k += 1) cmds.push({ kind: int(), arg: text().t });
  const timers = [];
  for (let k = 0; k < timerCount; k += 1) timers.push(int());
  if (!end()) throw new Error("the step has more than it says");
  return { frame, version, used, nodes, attrs, cmds, keys, timers, nav, size };
}

/**
 * Reads numbers and texts as `encode` in `main.roc` writes them: words
 * separated by one space, texts as `<bytes>:<text>`.
 */
function reader(bytes) {
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
  let i = 0;
  const space = () => {
    if (i < bytes.length) {
      if (bytes[i] !== 0x20) throw new Error(`expected a space at byte ${i}`);
      i += 1;
    }
  };
  // Numbers are read as JavaScript numbers: exact up to 2^53, rounded above.
  // That is safe here. Counts and sizes are compared against ADR 0027's
  // bounds (65536 nodes, 64 attrs, 64 KiB text), so a huge, rounded value is
  // still refused; attribute values the shim uses (packed padding up to
  // 2^42, colors, pixels, handler indexes) stay below 2^53.
  const int = () => {
    const start = i;
    let negative = false;
    if (bytes[i] === 0x2d) {
      negative = true;
      i += 1;
    }
    let n = 0;
    let digits = 0;
    while (i < bytes.length && bytes[i] >= 0x30 && bytes[i] <= 0x39) {
      n = n * 10 + (bytes[i] - 0x30);
      i += 1;
      digits += 1;
    }
    if (digits === 0 || digits > 19) throw new Error(`expected a number at byte ${start}`);
    space();
    return negative ? -n : n;
  };
  const text = () => {
    let n = 0;
    let digits = 0;
    while (i < bytes.length && bytes[i] >= 0x30 && bytes[i] <= 0x39) {
      n = n * 10 + (bytes[i] - 0x30);
      i += 1;
      digits += 1;
    }
    if (digits === 0 || bytes[i] !== 0x3a) throw new Error(`expected a text at byte ${i}`);
    i += 1;
    if (i + n > bytes.length) throw new Error("a text runs past the end");
    const t = decoder.decode(bytes.subarray(i, i + n));
    i += n;
    space();
    return { t, n };
  };
  const word = () => {
    const start = i;
    while (i < bytes.length && bytes[i] !== 0x20) i += 1;
    const w = decoder.decode(bytes.subarray(start, i));
    space();
    return w;
  };
  return { int, text, word, end: () => i === bytes.length };
}

/**
 * An HTTP request as `request` in `main.roc` writes it: `id timeout method
 * url mime headers (name value)... body`.
 */
export function readRequest(arg) {
  const { int, text, end } = reader(new TextEncoder().encode(arg));
  const id = int();
  const timeout = int();
  const method = text().t;
  const url = text().t;
  const mime = text().t;
  const count = int();
  if (count > MAX_HEADERS) throw new Error(`the request has ${count} headers, more than ${MAX_HEADERS}`);
  const headers = [];
  for (let k = 0; k < count; k += 1) headers.push([text().t, text().t]);
  const body = text();
  if (!end()) throw new Error("the request has more than it says");
  return { id, timeout, method, url, mime, headers, body: body.t, bytes: body.n };
}

/**
 * A link has its URL (tag 67) and an image its source (68), each once and
 * at most MAX_URL bytes, and no other node has those tags or a
 * description (69), as `frame::build` in the tui host checks.
 */
function addresses(i, kind, plain) {
  const count = (tag) => plain.filter((a) => a.tag === tag).length;
  const want = { [TAG.URL]: kind === KIND.LINK ? 1 : 0, [TAG.SRC]: kind === KIND.IMAGE ? 1 : 0 };
  for (const [tag, n] of Object.entries(want)) {
    if (count(Number(tag)) !== n) throw new Error(`node ${i} (kind ${kind}) has ${count(Number(tag))} attributes ${tag}, not ${n}`);
  }
  if (count(TAG.DESCRIPTION) > (kind === KIND.IMAGE ? 1 : 0)) throw new Error(`node ${i} (kind ${kind}) has a description it can't have`);
  for (const a of plain) {
    if ((a.tag === TAG.URL || a.tag === TAG.SRC) && a.bytes > MAX_URL) throw new Error(`node ${i} has a URL of ${a.bytes} bytes, more than ${MAX_URL}`);
  }
}

/**
 * A radio option has its handler (tag 71) and whether it has the chosen
 * value (62), a group which option is chosen (70), each once, and no other
 * node has 70 or 71, as `radio_tags` in the tui host checks.
 */
function radioTags(i, kind, plain) {
  for (const [tag, on] of [[TAG.RADIO, KIND.RADIO_GROUP], [TAG.ON_SELECT, KIND.RADIO_OPTION]]) {
    const n = plain.filter((a) => a.tag === tag).length;
    if (n !== (kind === on ? 1 : 0)) throw new Error(`node ${i} (kind ${kind}) has ${n} attributes ${tag}`);
  }
  if (kind !== KIND.RADIO_OPTION) return;
  const valid = plain.length === 2
    && plain.some((a) => a.tag === TAG.ON_SELECT && a.a >= 0)
    && plain.some((a) => a.tag === TAG.CHECKED && (a.a === 0 || a.a === 1));
  if (!valid) throw new Error(`node ${i} is not a valid radio option`);
}

/**
 * A radio group is a label and then options only, and the one it says is
 * chosen is the first that has the chosen value.
 */
function checkRadio(idx, out) {
  const kids = out[idx].children.map((c) => out[c]);
  const options = kids.slice(1);
  if (kids.length === 0 || kids[0].kind === KIND.RADIO_OPTION || options.some((o) => o.kind !== KIND.RADIO_OPTION)) {
    throw new Error(`node ${idx} is not a label with radio options`);
  }
  const says = attr(out[idx], TAG.RADIO);
  if (says.a !== options.findIndex((o) => attr(o, TAG.CHECKED).a === 1) || (says.b !== 0 && says.b !== 1)) {
    throw new Error(`node ${idx} has the radio option ${says.a} chosen, and that isn't so`);
  }
}

/** The roles of `Region`, by their code; a heading (5) also has a level. */
const ROLES = [null, "main", "navigation", "complementary", "contentinfo", "heading"];

const CONTAINERS = new Set([KIND.EL, KIND.ROW, KIND.WRAPPED_ROW, KIND.COLUMN, KIND.PARAGRAPH]);

/** What the attributes of `Input.pressed` and `Region` are called, and the kinds they say something about. */
const MEANINGS = new Map([
  [TAG.PRESSED, ["Input.pressed", new Set([KIND.BUTTON])]],
  [TAG.CURRENT, ["Region.current", new Set([KIND.LINK])]],
  [TAG.REGION, ["a Region", CONTAINERS]],
  [TAG.NAME, ["Region.description", new Set([...CONTAINERS, KIND.BUTTON, KIND.LINK])]],
]);

/** Those attributes hold values they can have, on any node, as `meanings` in the tui host checks. */
function meanings(i, kind, plain) {
  for (const { tag, a, b } of plain) {
    const valid = tag === TAG.PRESSED ? (a === 0 || a === 1) && b === 0
      : tag === TAG.CURRENT ? a === 1 && b === 0
      : tag !== TAG.REGION || (a === 5 ? b >= 1 && b <= 6 : a >= 1 && a <= 4 && b === 0);
    if (!valid) throw new Error(`node ${i} (kind ${kind}) has attribute ${tag} with ${a} and ${b}`);
  }
}

/** Placements of a Nearby wrapper (ADR 0027 amendment). */
const PLACEMENT = ["behindContent", "inFront", "above", "below", "onLeft", "onRight"];

function allowedChildren(kind) {
  switch (kind) {
    case KIND.NONE: case KIND.TEXT: case KIND.IMAGE: return 0;
    case KIND.EL: case KIND.BUTTON: case KIND.NEARBY: case KIND.LINK: case KIND.RADIO_OPTION: return 1;
    case KIND.INPUT: case KIND.CHECKBOX: return 2;
    default: return null;
  }
}

/**
 * The tree of a frame, checked as the terminal's host checks it
 * (`frame::build`): known kinds, the number of children each kind has, the
 * bounds, and Nearby wrappers only after a node's regular children.
 */
export function build(nodes, attrs) {
  if (nodes.length === 0) throw new Error("the frame has no nodes");
  if (nodes.length > MAX_NODES) throw new Error(`the frame has ${nodes.length} nodes, more than ${MAX_NODES}`);
  const out = [];
  const open = [];
  let next = 0;
  const arity = (idx) => {
    const node = out[idx];
    const want = allowedChildren(node.kind);
    if (want !== null && node.children.length !== want) {
      throw new Error(`node ${idx} (kind ${node.kind}) has ${node.children.length} children`);
    }
    if (node.kind === KIND.RADIO_GROUP) checkRadio(idx, out);
  };
  nodes.forEach((wire, i) => {
    const { kind, size, attrs: count, text, bytes } = wire;
    if (kind > KIND.RADIO_OPTION || kind < 0) throw new Error(`node ${i} has an unknown kind ${kind}`);
    if (i > 0 && open.length === 0) throw new Error(`node ${i} is outside the root`);
    if (count > MAX_ATTRS) throw new Error(`node ${i} has ${count} attributes, more than ${MAX_ATTRS}`);
    if (bytes > MAX_TEXT) throw new Error(`node ${i} has a text of ${bytes} bytes, more than ${MAX_TEXT}`);
    const end = next + count;
    if (end > attrs.length) throw new Error(`node ${i} has more attributes than the frame`);
    const own = attrs.slice(next, end);
    for (const a of own) {
      if (a.bytes > MAX_TEXT) throw new Error(`an attribute of node ${i} has a text over ${MAX_TEXT} bytes`);
    }
    next = end;
    const { plain, states } = splitStates(i, own);
    addresses(i, kind, plain);
    radioTags(i, kind, plain);
    meanings(i, kind, plain);
    const top = open.length > 0 ? open[open.length - 1] : null;
    const parent = top === null ? null : top.at;
    if (kind === KIND.RADIO_OPTION && (parent === null || out[parent].kind !== KIND.RADIO_GROUP)) throw new Error(`node ${i} is a radio option outside a group`);
    let placement = null;
    if (kind === KIND.NEARBY) {
      if (parent === null) throw new Error(`node ${i} (Nearby) cannot be the frame root`);
      const pk = out[parent].kind;
      if (pk === KIND.NONE || pk === KIND.TEXT || pk === KIND.NEARBY || pk === KIND.RADIO_OPTION) throw new Error(`node ${i} (Nearby) cannot attach to kind ${pk}`);
      if (size !== 1) throw new Error(`node ${i} (Nearby) must have 1 child, has ${size}`);
      if (plain.length !== 1 || plain[0].tag !== TAG.NEARBY) throw new Error(`node ${i} (Nearby) must have exactly one NEARBY attribute`);
      placement = plain[0].a;
      if (!(placement >= 0 && placement < PLACEMENT.length)) throw new Error(`node ${i} (Nearby) has invalid placement ${placement}`);
    }
    let nth = 0;
    if (top !== null) {
      top.waiting -= 1;
      if (placement !== null) {
        nth = out[parent].nearby.filter(([p]) => p === placement).length;
        out[parent].nearby.push([placement, i]);
      } else {
        if (out[parent].nearby.length > 0) throw new Error(`node ${i} cannot follow a Nearby child of node ${parent}`);
        nth = out[parent].children.length;
        out[parent].children.push(i);
      }
    }
    out.push({ kind, text, attrs: plain, states, children: [], nearby: [], parent, nth, placement });
    if (size > 0) {
      if (size > MAX_NODES) throw new Error(`node ${i} has ${size} children`);
      open.push({ at: i, waiting: size });
      if (open.length > MAX_DEPTH) throw new Error(`the frame nests deeper than ${MAX_DEPTH}`);
    } else {
      arity(i);
    }
    while (open.length > 0 && open[open.length - 1].waiting === 0) arity(open.pop().at);
  });
  if (open.length > 0) throw new Error("the frame ends before all children came");
  if (next !== attrs.length) throw new Error("the frame has attributes that belong to no node");
  return out;
}

/** The tags a state may change, as `frame.rs`'s `tag::decoration`. */
function decoration(tag) {
  return tag === TAG.ALPHA || (tag >= TAG.BOLD && tag <= TAG.FONT_COLOR) || tag === TAG.BACKGROUND || tag === TAG.BORDER_COLOR || tag === TAG.SHADOW;
}

/** A node's attributes without its states, and the states: each marker with the decorations after it. */
function splitStates(i, own) {
  const plain = [];
  const states = [];
  for (let k = 0; k < own.length; k += 1) {
    const a = own[k];
    if (a.tag !== TAG.STATE) {
      plain.push(a);
      continue;
    }
    if (!(a.a >= 1 && a.a <= 3)) throw new Error(`node ${i} has a state ${a.a} that isn't one`);
    if (!(a.b >= 0 && k + a.b < own.length)) throw new Error(`node ${i} has a state with more attributes than it has`);
    const decorations = own.slice(k + 1, k + 1 + a.b);
    for (const d of decorations) if (!decoration(d.tag)) throw new Error(`node ${i} has attribute ${d.tag} in a state, which isn't a decoration`);
    states.push([a.a, decorations]);
    k += a.b;
  }
  return { plain, states };
}

// --- Drawing --------------------------------------------------------------

function attr(node, tag) {
  for (let k = node.attrs.length - 1; k >= 0; k -= 1) if (node.attrs[k].tag === tag) return node.attrs[k];
  return null;
}

function px(n) {
  return `${n}px`;
}

/** A colour `0xTTRRGGBB`, `TT` its transparency (255 minus alpha): `#rrggbb` when opaque. */
export function color(n) {
  const v = Math.min(Math.max(Math.trunc(n), 0), 0xffffffff);
  const rgb = v % 0x1000000;
  const alpha = 255 - Math.floor(v / 0x1000000);
  if (alpha === 255) return `#${rgb.toString(16).padStart(6, "0")}`;
  return `rgba(${Math.floor(rgb / 65536)}, ${Math.floor(rgb / 256) % 256}, ${rgb % 256}, ${Math.round((alpha / 255) * 1000) / 1000})`;
}

/** `Border.shadow` and its kin as a CSS shadow: `a` the colour, `b` 1 inside, the text `x,y,size,blur`. */
export function shadow(a) {
  const parts = a.text.split(",").map(Number);
  if (parts.length !== 4 || parts.some((p) => !Number.isFinite(p))) return null;
  const [x, y, size, blur] = parts;
  return `${a.b === 1 ? "inset " : ""}${px(x)} ${px(y)} ${px(Math.max(blur, 0))} ${px(size)} ${color(a.a)}`;
}

/** `Font.family`: generic families as keywords, other names as CSS strings with every risky character escaped. */
export function fontFamily(names) {
  return names.split(",").map((name) => name.trim()).filter((name) => name.length > 0).map((name) =>
    GENERIC.has(name.toLowerCase())
      ? name.toLowerCase()
      : `"${[...name].map((c) => (/[A-Za-z0-9 _-]/.test(c) ? c : `\\${c.codePointAt(0).toString(16)} `)).join("")}"`
  ).join(", ");
}

/** The DOM id of an `Element.id`, or null for a name outside `[A-Za-z0-9_-]`. */
export function domId(name) {
  return ID_NAME.test(name) ? `${ID_PREFIX}${name}` : null;
}

/** Set an attribute to `value`, or remove it for null; untouched when it is already so. */
function setOrRemove(el, name, value) {
  if (value === null) {
    if (el.hasAttribute(name)) el.removeAttribute(name);
  } else if (el.getAttribute(name) !== value) {
    el.setAttribute(name, value);
  }
}

/** The text of a subtree (a placeholder's). */
function plainText(tree, at) {
  const node = tree[at];
  if (node.kind === KIND.TEXT) return node.text;
  return node.children.map((c) => plainText(tree, c)).join("");
}

/** The name an element's `Element.id` gives it, or null. */
function nodeName(node) {
  const id = attr(node, TAG.ID);
  return id === null ? null : domId(id.text);
}

/**
 * What Tab can reach in `box`, in tree order; with `all`, also what is
 * inert behind a dialog (for where focus was before one opened).
 */
function focusables(box, all = false) {
  return [...box.querySelectorAll("button, input, a[href], [tabindex]")].filter((el) => !el.disabled && el.tabIndex >= 0 && (all || el.closest("[inert]") === null) && el.getClientRects().length > 0);
}

/** The nearest element of the app above `el`, or null at `root`. */
function punkParent(el, root) {
  for (let at = el.parentElement; at !== null && at !== root; at = at.parentElement) {
    if (at.__punk !== undefined) return at;
  }
  return null;
}

/** The app's elements right under `el` (through the shim's own wrappers), in order. */
function punkChildren(el) {
  const out = [];
  const walk = (node) => {
    for (const child of node.children) {
      if (child.__punk !== undefined) out.push(child);
      else walk(child);
    }
  };
  walk(el);
  return out;
}

/** The options of a radio group on the page, in order. */
function radioOptions(group) {
  return punkChildren(group.__punk.box);
}

/** Whether `node` fills vertically without its own upper bound (`px`, `maximum`, or `clipY`). */
function unboundedHeightFill(node) {
  const h = attr(node, TAG.HEIGHT);
  if (h === null || h.a !== 1) return false;
  if (Number(h.text.split(",")[1]) > 0) return false;
  const clip = attr(node, TAG.CLIP);
  return clip === null || (clip.a & 2) === 0;
}

/**
 * Nodes on an unbroken vertical `height fill` chain from the page root (`0`)
 * that leads to a `height fill` + `scrollbarY` descendant (#605). Only these
 * nodes keep the window height (`flex: <portion> 1 0px; min-height: 0`) so the
 * scroll box has a bounded height; every other unbounded `height fill` grows
 * with its content. A `scrollbarY` with its own bound (`px`, `maximum`) does
 * not bound its ancestors.
 */
export function boundedScrollChains(tree) {
  const bounded = new Set();
  const walk = (at) => {
    const node = tree[at];
    if (!unboundedHeightFill(node)) return false;
    if (attr(node, TAG.SCROLL_Y) !== null) {
      bounded.add(at);
      return true;
    }
    if (node.kind !== KIND.EL && node.kind !== KIND.COLUMN && node.kind !== KIND.ROW && node.kind !== KIND.BUTTON && node.kind !== KIND.LINK) {
      return false;
    }
    let leads = false;
    for (const c of node.children) {
      if (walk(c)) leads = true;
    }
    if (leads) bounded.add(at);
    return leads;
  };
  if (tree.length > 0) walk(0);
  return bounded;
}

class Page {
  constructor(root, event) {
    this.root = root;
    this.doc = root.ownerDocument;
    this.event = event;
    this.inView = [];
    this.bounded = new Set();
    this.serial = 0;
    this.trap = null;
    this.scopes = [];
    this.inert = [];
    // Where links may go and images come from (`checkUrl`), and the URLs
    // already refused, each warned about once.
    this.urls = { links: [], mailto: false, images: [] };
    this.refused = new Set();
    this.misplaced = new Set();
    root.replaceChildren();
    root.classList.add("punk-root");
  }

  error(message) {
    const box = this.doc.createElement("div");
    box.className = "punk-error";
    box.setAttribute("role", "alert");
    box.textContent = message;
    this.root.replaceChildren(box);
  }

  draw(tree) {
    this.inView = [];
    this.bounded = boundedScrollChains(tree);
    // Where focus is, as a key that finds it again in the new frame.
    const focused = this.focused();
    const before = focused === null ? null : { key: this.keyOf(focused), group: this.groupKeyOf(focused), index: focusables(this.root, true).indexOf(focused) };
    const current = this.root.firstElementChild;
    const drawn = this.patch(current !== null && current.__punk !== undefined ? current : null, tree, 0, "column", null, !this.bounded.has(0));
    if (this.root.firstElementChild !== drawn || this.root.childElementCount !== 1) this.root.replaceChildren(drawn);
    this.refocus(focused, before);
    for (const el of this.inView) el.scrollIntoView({ block: "nearest" });
  }

  /** The app's element that has focus, or null. */
  focused() {
    const active = this.doc.activeElement;
    return active !== null && active !== this.root && this.root.contains(active) ? active : null;
  }

  /**
   * How focus finds `el` again in the next frame, as the terminal does
   * (`FocusKey` in platforms/tui/host/src/frame.rs): its `Element.id`, or
   * else its path from the root.
   */
  keyOf(el) {
    const owner = this.ownerOf(el);
    if (owner === null) return null;
    if (owner.__punk.kind === KIND.RADIO_OPTION) {
      const group = punkParent(owner, this.root);
      return `${this.keyOf(group)}#${radioOptions(group).indexOf(owner)}`;
    }
    return owner.__punk.name !== null ? `id:${owner.__punk.name}` : `path:${this.pathOf(owner)}`;
  }

  /** The key of the radio group that `el` is an option of, or null. */
  groupKeyOf(el) {
    const owner = this.ownerOf(el);
    return owner !== null && owner.__punk.kind === KIND.RADIO_OPTION ? this.keyOf(punkParent(owner, this.root)) : null;
  }

  /** The key of an `inFront` scope: its content's id, or its path. */
  scopeKey(wrapper) {
    const content = punkChildren(wrapper)[0] ?? null;
    if (content !== null && content.__punk.name !== null) return `id:${content.__punk.name}`;
    return `path:${this.pathOf(wrapper)}`;
  }

  /**
   * The steps from the root to `el`: a regular child by its place among its
   * parent's children, a nearby element by its placement and its place among
   * those, so a change in one doesn't move the other.
   */
  pathOf(el) {
    const steps = [];
    for (let at = el; at !== null && at !== this.root;) {
      const parent = punkParent(at, this.root);
      if (parent === null) break;
      const siblings = punkChildren(parent);
      if (at.__punk.kind === KIND.NEARBY) {
        const placement = at.dataset.placement;
        steps.push(`${placement}${siblings.filter((c) => c.__punk.kind === KIND.NEARBY && c.dataset.placement === placement).indexOf(at)}`);
      } else {
        steps.push(String(siblings.filter((c) => c.__punk.kind !== KIND.NEARBY).indexOf(at)));
      }
      at = parent;
    }
    return steps.reverse().join("/");
  }

  /** The focusable element with `key` inside `box`, or null. */
  find(key, box) {
    if (key === null) return null;
    return focusables(box, false).find((el) => this.keyOf(el) === key) ?? null;
  }

  /**
   * ADR 0027's focus scopes (overlays amendment), as the terminal keeps them
   * (`refocus` in platforms/tui/host/src/lib.rs). Every `inFront` element with
   * something focusable in it is a scope; the last one is active, and the
   * rest of the page is `inert` while it is there. A stack holds one saved
   * focus per open scope: opening one moves focus to its first focusable
   * element, closing one returns focus to what it saved (by id, then path,
   * then the nearest preceding focusable element).
   */
  refocus(focused, before) {
    for (const el of this.inert) el.inert = false;
    this.inert = [];
    const scopes = [...this.root.querySelectorAll(".punk-nearby[data-placement=inFront]")].filter((w) => focusables(w, true).length > 0).slice(0, MAX_DEPTH);
    const keys = scopes.map((w) => this.scopeKey(w));
    const oldTop = this.scopes.length > 0 ? this.scopes[this.scopes.length - 1].key : null;
    let common = 0;
    while (common < this.scopes.length && common < keys.length && this.scopes[common].key === keys[common]) common += 1;
    const popped = this.scopes.length > common;
    const lowestPopped = popped ? this.scopes[common].saved : undefined;
    this.scopes.length = common;
    const pushed = keys.length > common;
    for (let k = common; k < keys.length; k += 1) {
      const saved = k === common ? (lowestPopped !== undefined ? lowestPopped : before) : null;
      this.scopes.push({ key: keys[k], saved });
    }
    const top = scopes.length > 0 ? scopes[scopes.length - 1] : null;
    this.trap = top;
    if (top !== null) {
      for (let el = top; el !== this.root && el.parentElement !== null; el = el.parentElement) {
        for (const sibling of el.parentElement.children) {
          if (sibling !== el && !sibling.inert) {
            sibling.inert = true;
            this.inert.push(sibling);
          }
        }
      }
    }
    const box = top ?? this.root;
    const newTop = keys.length > 0 ? keys[keys.length - 1] : null;
    if (pushed && newTop !== oldTop) {
      focusables(box, false)[0]?.focus();
      return;
    }
    if (popped && !pushed) {
      if (lowestPopped === null) this.focused()?.blur();
      else this.restore(lowestPopped, box);
      return;
    }
    // The same scope: focus stays, or finds its element again if the
    // element it was on went away.
    if (before === null) return;
    if (focused !== null && focused.isConnected && box.contains(focused)) {
      if (this.focused() !== focused) focused.focus({ preventScroll: true });
      return;
    }
    this.restore(before, box);
  }

  /**
   * Focus `saved` again inside `box`: by its key, or where Tab enters the
   * radio group it was in, or the nearest focusable before where it was.
   */
  restore(saved, box) {
    let found = this.find(saved.key, box);
    if (found === null && saved.group !== null) found = focusables(box, false).find((el) => this.groupKeyOf(el) === saved.group) ?? null;
    if (found !== null) {
      found.focus({ preventScroll: true });
      return;
    }
    const all = focusables(box, false);
    const target = saved.index <= 0 ? all[0] : (all[saved.index - 1] ?? all[all.length - 1]);
    target?.focus({ preventScroll: true });
  }

  /** Tab and Shift+Tab inside a dialog: round, never out of it. True when handled. */
  tabInTrap(backwards) {
    if (this.trap === null || !this.trap.isConnected) return false;
    const list = focusables(this.trap);
    if (list.length === 0) return false;
    const at = list.indexOf(this.doc.activeElement);
    const next = at < 0 ? 0 : (at + (backwards ? list.length - 1 : 1)) % list.length;
    list[next].focus();
    return true;
  }

  /** The DOM element that draws `tree[at]`: `dom` changed in place when it draws the same kind, or a new one. */
  patch(dom, tree, at, direction, parentNode, growHeight = false) {
    const node = tree[at];
    const titled = attr(node, TAG.TITLE) !== null && (node.kind === KIND.EL || node.kind === KIND.ROW || node.kind === KIND.COLUMN);
    // Several lines are a <textarea>, so a change to or from them is a new element.
    const multiline = node.kind === KIND.INPUT && attr(node, TAG.INPUT)?.a === 1;
    // An image whose source is refused is its description as text.
    const src = node.kind === KIND.IMAGE ? this.address(attr(node, TAG.SRC).text, "image") : null;
    const shape = `${node.kind}${titled ? "t" : ""}${multiline ? "m" : ""}${node.kind === KIND.IMAGE && src === null ? "d" : ""}`;
    if (dom === null || dom.__punk.shape !== shape) dom = this.create(node, shape, titled);
    const state = dom.__punk;
    state.click = null;
    state.key = null;
    state.focus = null;
    state.blur = null;
    state.change = null;
    state.toggle = null;
    state.select = null;
    dom.style.cssText = "";
    if (state.box !== null) state.box.style.cssText = "";
    const grow = growHeight && !this.bounded.has(at);
    this.layout(dom, node, direction, parentNode, grow);
    this.look(state.box ?? dom, node);
    this.identify(dom, node);
    this.events(dom, node);
    this.meaning(dom, node);
    const own = direction === "inline" ? "inline" : this.direction(node);
    const height = attr(node, TAG.HEIGHT);
    const maxHeight = height === null ? 0 : Number(height.text.split(",")[1]);
    const clip = attr(node, TAG.CLIP);
    const boundedHeight = (height !== null && height.a === 2) || maxHeight > 0 || (clip !== null && (clip.a & 2) !== 0) || attr(node, TAG.SCROLL_Y) !== null || node.kind === KIND.NEARBY;
    const childGrowHeight = grow && !boundedHeight;
    switch (node.kind) {
      case KIND.TEXT:
        if (dom.textContent !== node.text) dom.textContent = node.text;
        if (direction === "inline") {
          dom.classList.add("punk-inline");
        } else {
          dom.classList.remove("punk-inline");
          const wraps = parentNode !== null && (parentNode.kind === KIND.PARAGRAPH || (attr(parentNode, TAG.WIDTH)?.a === 1));
          dom.classList.toggle("punk-wrap", wraps);
        }
        break;
      case KIND.INPUT:
        this.input(dom, tree, node);
        break;
      case KIND.CHECKBOX:
        this.checkbox(dom, tree, node);
        break;
      case KIND.RADIO_GROUP:
        this.radioGroup(dom, tree, node);
        break;
      case KIND.RADIO_OPTION:
        this.radioOption(dom, tree, node);
        break;
      case KIND.TABLE:
        this.table(dom, tree, node);
        break;
      case KIND.IMAGE:
        this.image(dom, node, src);
        break;
      case KIND.LINK:
        this.link(dom, node);
        this.children(dom, tree, node.children, own, node, null, childGrowHeight);
        break;
      default:
        this.children(state.box ?? dom, tree, node.children, own, node, state.title, childGrowHeight);
    }
    if (titled) state.title.textContent = attr(node, TAG.TITLE).text;
    this.nearby(dom, tree, node);
    return dom;
  }

  create(node, shape, titled) {
    const doc = this.doc;
    let dom;
    const state = { kind: node.kind, shape, click: null, key: null, focus: null, blur: null, change: null, toggle: null, select: null, same: false, box: null, title: null, control: null, label: null, name: null };
    switch (node.kind) {
      case KIND.BUTTON:
        dom = doc.createElement("button");
        dom.type = "button";
        dom.className = "punk-button";
        break;
      case KIND.INPUT: {
        dom = doc.createElement("div");
        dom.className = "punk-field";
        const label = doc.createElement("label");
        label.className = "punk-label";
        const control = doc.createElement(shape.endsWith("m") ? "textarea" : "input");
        if (control.tagName === "INPUT") control.type = "text";
        control.className = "punk-input";
        control.id = `punk-shim-${(this.serial += 1)}`;
        label.htmlFor = control.id;
        dom.append(label, control);
        state.control = control;
        state.label = label;
        state.box = control;
        break;
      }
      case KIND.CHECKBOX: {
        dom = doc.createElement("div");
        dom.className = "punk-field";
        const label = doc.createElement("label");
        label.className = "punk-label";
        const control = doc.createElement("input");
        control.type = "checkbox";
        control.className = "punk-checkbox";
        control.id = `punk-shim-${(this.serial += 1)}`;
        label.htmlFor = control.id;
        dom.append(label, control);
        state.control = control;
        state.label = label;
        break;
      }
      case KIND.RADIO_GROUP: {
        dom = doc.createElement("div");
        dom.className = "punk-field punk-radio";
        dom.setAttribute("role", "radiogroup");
        const label = doc.createElement("div");
        label.className = "punk-label";
        label.id = `punk-shim-${(this.serial += 1)}`;
        const box = doc.createElement("div");
        box.className = "punk-options";
        dom.append(label, box);
        state.label = label;
        state.box = box;
        state.group = `punk-radio-${(radioGroups += 1)}`;
        break;
      }
      case KIND.RADIO_OPTION: {
        // The label around the control: a click on its text chooses it.
        dom = doc.createElement("label");
        dom.className = "punk-option";
        const control = doc.createElement("input");
        control.type = "radio";
        control.className = "punk-checkbox";
        dom.append(control);
        state.control = control;
        break;
      }
      case KIND.TEXT:
        dom = doc.createElement("div");
        dom.className = "punk-text";
        break;
      case KIND.LINK:
        dom = doc.createElement("a");
        dom.className = "punk-node punk-link";
        break;
      case KIND.IMAGE:
        if (shape.endsWith("d")) {
          dom = doc.createElement("div");
          dom.className = "punk-text punk-image-text";
        } else {
          dom = doc.createElement("img");
          dom.className = "punk-image";
          dom.referrerPolicy = "no-referrer";
          dom.loading = "lazy";
          dom.decoding = "async";
        }
        break;
      default:
        if (titled) {
          dom = doc.createElement("fieldset");
          dom.className = "punk-node punk-titled";
          const legend = doc.createElement("legend");
          legend.className = "punk-title";
          dom.append(legend);
          state.title = legend;
        } else {
          dom = doc.createElement("div");
          dom.className = node.kind === KIND.NEARBY ? "punk-nearby" : "punk-node";
        }
    }
    dom.__punk = state;
    this.listen(dom, state);
    return dom;
  }

  /**
   * The URL a link (`use` "link") or an image ("image") may have, resolved
   * against the page's address, or null: a refused URL is warned about
   * once in the console, and the app goes on (ADR 0027: degrade, never
   * fail at runtime).
   */
  address(raw, use) {
    const href = checkUrl(raw, use, this.urls, this.doc.defaultView.location.href);
    if (href === null && !this.refused.has(`${use} ${raw}`)) {
      if (this.refused.size < 256) this.refused.add(`${use} ${raw}`);
      console.warn(`punk: the ${use} URL ${JSON.stringify(raw.slice(0, 200))} is not one punk.toml allows, so it is left out`);
    }
    return href;
  }

  /** A link: its checked URL as the `href` property, or none, which leaves its label as text. */
  link(dom, node) {
    const url = attr(node, TAG.URL);
    const href = this.address(url.text, "link");
    if (href === null) dom.removeAttribute("href");
    else if (dom.href !== href) dom.href = href;
    dom.referrerPolicy = "no-referrer";
    if (url.a === 1) {
      dom.target = "_blank";
      dom.rel = "noopener noreferrer";
    } else {
      dom.removeAttribute("target");
      dom.removeAttribute("rel");
    }
  }

  /** An image: its checked source and description as properties, or its description as text. */
  image(dom, node, src) {
    const description = attr(node, TAG.DESCRIPTION)?.text ?? "";
    if (src === null) {
      if (dom.textContent !== description) dom.textContent = description;
      return;
    }
    if (dom.alt !== description) dom.alt = description;
    if (dom.src !== src) dom.src = src;
  }

  /** Listeners, added once per element: they read the handler of the frame on the page when they fire. */
  listen(dom, state) {
    const target = state.control ?? dom;
    dom.addEventListener("click", (event) => {
      if (state.click === null) return;
      // A click inside a nested element with its own onClick is that one's.
      if (event.__punkHandled) return;
      event.__punkHandled = true;
      this.event(state.click, "", false);
    });
    if (state.kind === KIND.RADIO_GROUP) {
      // The focus is the group's: moving it between options is no news.
      dom.addEventListener("focusin", (event) => {
        this.radioStop(dom);
        if (state.focus !== null && !dom.contains(event.relatedTarget)) this.event(state.focus, "", false);
      });
      dom.addEventListener("focusout", (event) => {
        if (dom.contains(event.relatedTarget)) return;
        this.radioStop(dom, false);
        if (state.blur !== null) this.event(state.blur, "", false);
      });
      return;
    }
    if (state.kind === KIND.RADIO_OPTION) {
      target.addEventListener("change", () => this.selectRadio(dom));
      return;
    }
    target.addEventListener("focus", () => {
      if (state.focus !== null) this.event(state.focus, "", false);
    });
    target.addEventListener("blur", () => {
      if (state.blur !== null) this.event(state.blur, "", false);
    });
    if (state.kind === KIND.INPUT) {
      target.addEventListener("input", () => {
        if (state.change !== null) this.event(state.change, target.value, false);
      });
    }
    if (state.kind === KIND.CHECKBOX) {
      target.addEventListener("change", () => {
        if (state.toggle !== null) this.event(state.toggle, "", target.checked);
      });
    }
  }

  direction(node) {
    switch (node.kind) {
      case KIND.ROW: case KIND.WRAPPED_ROW: return "row";
      case KIND.PARAGRAPH: return "inline";
      case KIND.TABLE: return "grid";
      default: return "column";
    }
  }

  /** Size and place in the parent, by ADR 0027's layout rules, as flexbox. */
  layout(dom, node, direction, parentNode, growHeight = false) {
    const style = dom.style;
    if (node.kind === KIND.NONE) {
      style.setProperty("display", "none");
      return;
    }
    if (node.kind === KIND.ROW) style.setProperty("flex-direction", "row");
    if (node.kind === KIND.WRAPPED_ROW) {
      style.setProperty("flex-direction", "row");
      style.setProperty("flex-wrap", "wrap");
    }
    // In a wrapped row a child keeps its own width: `fill` counts as `shrink`, as in the terminal.
    const inWrapped = parentNode !== null && parentNode !== undefined && parentNode.kind === KIND.WRAPPED_ROW;
    if (node.kind === KIND.PARAGRAPH) style.setProperty("display", "block");
    else if (direction === "inline" && node.kind !== KIND.TEXT) style.setProperty("display", "inline-flex");
    const width = attr(node, TAG.WIDTH);
    const height = attr(node, TAG.HEIGHT);
    const main = direction === "row" ? width : height;
    const cross = direction === "row" ? height : width;
    const mainSize = direction === "row" ? "width" : "height";
    const crossSize = direction === "row" ? "height" : "width";
    const alignX = attr(node, TAG.ALIGN_X);
    const alignY = attr(node, TAG.ALIGN_Y);
    const crossAlign = direction === "row" ? alignY : alignX;
    // fill with a maximum, and aligned: as wide as it may be, then aligned in
    // the room left over (elm-ui's `centerX, width (maximum 200 fill)`).
    const crossBounded = cross !== null && cross.a === 1 && Number(cross.text.split(",")[1]) > 0 && crossAlign !== null;
    const mainMax = main === null ? 0 : Number(main.text.split(",")[1]);
    const clip = attr(node, TAG.CLIP);
    // On the web, `height fill` along an unbounded vertical chain from the root
    // means at least the window height, growing with content (`flex: <portion> 0 auto`).
    // Only a chain leading to a `height fill` + `scrollbarY` descendant is marked
    // in `this.bounded` and keeps a bounded window height so the scroll container
    // scrolls (#605).
    const growMain = direction === "column" && growHeight && mainMax === 0 && (clip === null || (clip.a & 2) === 0);
    if (direction === "row" || direction === "column") {
      if (main !== null && main.a === 1 && !inWrapped) {
        if (growMain) {
          style.setProperty("flex", `${main.b} 0 auto`);
        } else {
          style.setProperty("flex", `${main.b} 1 0px`);
          style.setProperty(`min-${mainSize}`, "0");
        }
      } else {
        style.setProperty("flex", "0 0 auto");
        if (main !== null && main.a === 2) style.setProperty(mainSize, px(main.b));
      }
      if (crossBounded) style.setProperty(crossSize, "100%");
      else if (cross !== null && cross.a === 1) style.setProperty("align-self", "stretch");
      else if (cross !== null && cross.a === 2) style.setProperty(crossSize, px(cross.b));
    } else {
      // A cell of a table, or something inside a paragraph: sizes as given.
      if (width !== null && width.a === 2) style.setProperty("width", px(width.b));
      if (height !== null && height.a === 2) style.setProperty("height", px(height.b));
    }
    for (const [length, name] of [[width, "width"], [height, "height"]]) {
      if (length === null) continue;
      const [min, max] = length.text.split(",").map(Number);
      if (min > 0) style.setProperty(`min-${name}`, px(min));
      if (max > 0) style.setProperty(`max-${name}`, px(max));
    }
    // Alignment in the space the parent gives.
    const self = ["flex-start", "center", "flex-end"];
    if (direction === "column") {
      if (alignX !== null && (crossBounded || !(width !== null && width.a === 1))) style.setProperty("align-self", self[alignX.a] ?? "flex-start");
      if (alignY !== null) this.autoMargins(style, alignY.a, "top", "bottom");
    } else if (direction === "row") {
      if (alignY !== null && (crossBounded || !(height !== null && height.a === 1))) style.setProperty("align-self", self[alignY.a] ?? "flex-start");
      if (alignX !== null) this.autoMargins(style, alignX.a, "left", "right");
    }
    const padding = attr(node, TAG.PADDING);
    if (padding !== null) {
      const top = Math.floor(padding.a / 2097152);
      const right = padding.a % 2097152;
      const bottom = Math.floor(padding.b / 2097152);
      const left = padding.b % 2097152;
      const box = dom.__punk.box ?? dom;
      box.style.setProperty("padding", `${px(top)} ${px(right)} ${px(bottom)} ${px(left)}`);
    }
    const spacing = attr(node, TAG.SPACING);
    if (spacing !== null) {
      if (node.kind === KIND.ROW) style.setProperty("column-gap", px(spacing.a));
      else if (node.kind === KIND.WRAPPED_ROW) style.setProperty("gap", `${px(spacing.b)} ${px(spacing.a)}`);
      else if (node.kind === KIND.RADIO_GROUP) dom.__punk.box.style.setProperty("gap", `${px(spacing.b)} ${px(spacing.a)}`);
      else if (node.kind === KIND.TABLE) style.setProperty("gap", `${px(spacing.b)} ${px(spacing.a)}`);
      else if (node.kind === KIND.PARAGRAPH) style.setProperty("line-height", `calc(1.2em + ${px(spacing.b)})`);
      else style.setProperty("row-gap", px(spacing.b));
    }
    if (attr(node, TAG.SCROLL_Y) !== null) {
      style.setProperty("overflow-y", "auto");
      style.setProperty("min-height", "0");
    }
    if (attr(node, TAG.IN_VIEW) !== null) this.inView.push(dom);
    if (node.nearby.length > 0) style.setProperty("position", "relative");
    if (node.nearby.some(([p]) => p === 0)) style.setProperty("isolation", "isolate");
    void parentNode;
  }

  autoMargins(style, align, start, end) {
    if (align === 1) {
      style.setProperty(`margin-${start}`, "auto");
      style.setProperty(`margin-${end}`, "auto");
    } else if (align === 2) {
      style.setProperty(`margin-${start}`, "auto");
    }
  }

  /** Font, background and border: typed values only. */
  look(dom, node) {
    const style = dom.style;
    const decorations = [];
    const shadows = [];
    let borderStyle = "solid";
    let bordered = false;
    for (const a of node.attrs) {
      switch (a.tag) {
        case TAG.BOLD: style.setProperty("font-weight", String(a.a >= 100 && a.a <= 900 ? Math.round(a.a / 100) * 100 : 700)); break;
        case TAG.ITALIC: style.setProperty("font-style", "italic"); break;
        case TAG.UNDERLINE: decorations.push("underline"); break;
        case TAG.STRIKE: decorations.push("line-through"); break;
        case TAG.FONT_COLOR: style.setProperty("color", color(a.a)); break;
        case TAG.FONT_SIZE: style.setProperty("font-size", px(a.a)); break;
        case TAG.FONT_FAMILY: style.setProperty("font-family", fontFamily(a.text)); break;
        case TAG.TEXT_ALIGN: style.setProperty("text-align", ["left", "center", "right"][a.a] ?? "left"); break;
        case TAG.LETTER_SPACING: style.setProperty("letter-spacing", px(a.a / 100)); break;
        case TAG.WORD_SPACING: style.setProperty("word-spacing", px(a.a / 100)); break;
        case TAG.BACKGROUND: style.setProperty("background-color", color(a.a)); break;
        case TAG.ALPHA: style.setProperty("opacity", String(Math.min(Math.max(a.a, 0), 1000) / 1000)); break;
        case TAG.POINTER: style.setProperty("cursor", "pointer"); break;
        case TAG.CLIP:
          if (a.a & 1) style.setProperty("overflow-x", "hidden");
          if (a.a & 2) style.setProperty("overflow-y", "hidden");
          break;
        case TAG.BORDER_WIDTH:
          bordered = true;
          style.setProperty("border-width", px(a.a));
          break;
        case TAG.BORDER_EACH:
          bordered = true;
          style.setProperty("border-width", [Math.floor(a.a / 2097152), a.a % 2097152, Math.floor(a.b / 2097152), a.b % 2097152].map(px).join(" "));
          break;
        case TAG.BORDER_STYLE: borderStyle = ["solid", "dashed", "dotted"][a.a] ?? "solid"; break;
        case TAG.SHADOW: {
          const value = shadow(a);
          if (value !== null) shadows.push(value);
          break;
        }
        case TAG.BORDER_COLOR: style.setProperty("border-color", color(a.a)); break;
        case TAG.ROUNDED: style.setProperty("border-radius", px(a.a)); break;
        default: break;
      }
    }
    if (decorations.length > 0) style.setProperty("text-decoration-line", decorations.join(" "));
    if (bordered) style.setProperty("border-style", borderStyle);
    if (shadows.length > 0) style.setProperty("box-shadow", shadows.join(", "));
    this.states(dom, node);
  }

  /**
   * `Element.mouseOver`, `focused` and `mouseDown`: each decoration a custom property and a
   * class, which `browser.css` turns into `:hover`, `:focus-within` and `:active` rules.
   */
  states(dom, node) {
    for (const name of [...dom.classList]) if (/^punk-(hover|focus|down)-/.test(name)) dom.classList.remove(name);
    for (const [state, decorations] of node.states ?? []) {
      const prefix = ["", "hover", "focus", "down"][state];
      const props = new Map();
      const lines = [];
      const shadows = [];
      for (const d of decorations) {
        switch (d.tag) {
          case TAG.ALPHA: props.set("opacity", String(Math.min(Math.max(d.a, 0), 1000) / 1000)); break;
          case TAG.BOLD: props.set("weight", String(d.a >= 100 && d.a <= 900 ? Math.round(d.a / 100) * 100 : 700)); break;
          case TAG.ITALIC: props.set("style", "italic"); break;
          case TAG.UNDERLINE: lines.push("underline"); break;
          case TAG.STRIKE: lines.push("line-through"); break;
          case TAG.FONT_COLOR: props.set("color", color(d.a)); break;
          case TAG.BACKGROUND: props.set("bg", color(d.a)); break;
          case TAG.BORDER_COLOR: props.set("border", color(d.a)); break;
          case TAG.SHADOW: {
            const value = shadow(d);
            if (value !== null) shadows.push(value);
            break;
          }
          default: break;
        }
      }
      if (lines.length > 0) props.set("lines", lines.join(" "));
      if (shadows.length > 0) props.set("shadow", shadows.join(", "));
      for (const [prop, value] of props) {
        dom.style.setProperty(`--punk-${prefix}-${prop}`, value);
        dom.classList.add(`punk-${prefix}-${prop}`);
      }
    }
  }

  identify(dom, node) {
    const id = attr(node, TAG.ID);
    const name = id === null ? null : domId(id.text);
    const target = dom.__punk.control ?? dom;
    dom.__punk.name = name;
    if (name === null) target.removeAttribute("id");
    else target.id = name;
    if (dom.__punk.control !== null && dom.__punk.label !== null) dom.__punk.label.htmlFor = target.id;
  }

  events(dom, node) {
    const state = dom.__punk;
    for (const a of node.attrs) {
      switch (a.tag) {
        case TAG.ON_CLICK: state.click = a.a; break;
        case TAG.ON_KEY: state.key = a.a; break;
        case TAG.ON_FOCUS: state.focus = a.a; break;
        case TAG.ON_LOSE_FOCUS: state.blur = a.a; break;
        case TAG.ON_CHANGE: state.change = a.a; break;
        case TAG.ON_TOGGLE: state.toggle = a.a; break;
        case TAG.ON_SELECT: state.select = a.a; break;
        default: break;
      }
    }
    // In a radio group the options get the focus.
    if (node.kind === KIND.RADIO_GROUP) return;
    // Elements with onClick or onKey can get focus, as in the terminal.
    const focusable = node.kind !== KIND.BUTTON && state.control === null && (state.click !== null || state.key !== null);
    if (focusable) dom.tabIndex = 0;
    else if (state.control === null && node.kind !== KIND.BUTTON) dom.removeAttribute("tabindex");
  }

  /**
   * What `Input.pressed` and `Region` tell a screen reader: a fixed role or
   * state, or a name, set or taken away in every frame. An element they say
   * nothing about goes without, with a warning, once per attribute.
   */
  meaning(dom, node) {
    const of = (tag) => {
      const a = attr(node, tag);
      const [name, kinds] = MEANINGS.get(tag);
      if (a === null || kinds.has(node.kind)) return a;
      if (!this.misplaced.has(tag)) {
        this.misplaced.add(tag);
        console.warn(`punk: ${name} says nothing about this element (kind ${node.kind}), so it is left out`);
      }
      return null;
    };
    const set = (name, value) => {
      if (value === null) dom.removeAttribute(name);
      else if (dom.getAttribute(name) !== value) dom.setAttribute(name, value);
    };
    const pressed = of(TAG.PRESSED);
    const current = of(TAG.CURRENT);
    const region = of(TAG.REGION);
    const name = of(TAG.NAME);
    if (node.kind === KIND.BUTTON) set("aria-pressed", pressed === null ? null : String(pressed.a === 1));
    if (node.kind === KIND.LINK) set("aria-current", current === null ? null : "step");
    if (CONTAINERS.has(node.kind)) {
      set("role", region === null ? null : ROLES[region.a]);
      set("aria-level", region !== null && region.a === 5 ? String(region.b) : null);
    }
    // The other kinds have a name of their own: a label, or an image's description.
    if (MEANINGS.get(TAG.NAME)[1].has(node.kind)) set("aria-label", name === null || name.text === "" ? null : name.text);
  }

  /** The children of a node: patched in place where they draw the same kind. */
  children(box, tree, indices, direction, node, skip, growHeight = false) {
    const existing = [...box.children].filter((c) => c !== skip && c.__punk !== undefined && c.__punk.kind !== KIND.NEARBY);
    // A child with an `Element.id` keeps its DOM element when it moves (its
    // focus, scroll and text selection with it); the others go by position.
    const wanted = new Set();
    for (const c of indices) {
      const name = nodeName(tree[c]);
      if (name !== null) wanted.add(name);
    }
    const named = new Map();
    const loose = [];
    for (const el of existing) {
      const name = el.__punk.name;
      if (name !== null && wanted.has(name) && !named.has(name)) named.set(name, el);
      else loose.push(el);
    }
    let next = 0;
    const drawn = indices.map((c) => {
      const name = nodeName(tree[c]);
      let reuse = null;
      if (name !== null && named.has(name)) {
        reuse = named.get(name);
        named.delete(name);
      } else if (next < loose.length) {
        reuse = loose[next];
        next += 1;
      }
      return this.patch(reuse, tree, c, direction, node, growHeight);
    });
    // Put them in order after the title (when there is one), and remove the rest.
    let at = skip ?? null;
    for (const el of drawn) {
      const next = at === null ? box.firstChild : at.nextSibling;
      if (next !== el) box.insertBefore(el, next);
      at = el;
    }
    for (const c of existing) if (!drawn.includes(c)) c.remove();
  }

  input(dom, tree, node) {
    const state = dom.__punk;
    const label = attr(node, TAG.LABEL);
    const position = label === null ? 3 : label.a;
    this.label(dom, tree, node.children[0], position, label);
    const control = state.control;
    if (control.value !== node.text) control.value = node.text;
    control.placeholder = plainText(tree, node.children[1]);
    // The kind of text (#365): several lines, a password, a number.
    const kind = attr(node, TAG.INPUT);
    const flags = kind === null ? 0 : kind.b;
    const password = kind !== null && (kind.a === 2 || kind.a === 3);
    if (control.tagName === "INPUT") {
      const type = password && (flags & 1) === 0 ? "password" : "text";
      if (control.type !== type) control.type = type;
    } else {
      // As many rows as the text has lines, as the terminal draws it.
      const rows = String(Math.min(node.text.split("\n").length, 1000));
      if (control.getAttribute("rows") !== rows) control.setAttribute("rows", rows);
    }
    const complete = password ? (kind.a === 2 ? "current-password" : "new-password") : null;
    setOrRemove(control, "autocomplete", complete);
    if (control.tagName === "TEXTAREA") control.spellcheck = (flags & 2) !== 0;
    const mode = attr(node, TAG.INPUT_MODE);
    setOrRemove(control, "inputmode", mode === null ? null : mode.a === 1 ? "numeric" : mode.a === 2 ? "decimal" : null);
  }

  checkbox(dom, tree, node) {
    const state = dom.__punk;
    const label = attr(node, TAG.LABEL);
    const position = label === null ? 3 : label.a;
    this.label(dom, tree, node.children[0], position, label);
    const checked = attr(node, TAG.CHECKED);
    state.control.checked = checked !== null && checked.a === 1;
  }

  /** A radio group: its label, and its options in a box of their own, below or beside each other. */
  radioGroup(dom, tree, node) {
    const state = dom.__punk;
    const label = attr(node, TAG.LABEL);
    this.label(dom, tree, node.children[0], label === null ? 3 : label.a, label);
    const radio = attr(node, TAG.RADIO);
    const direction = radio.b === 1 ? "row" : "column";
    state.box.style.setProperty("flex-direction", direction);
    if (radio.b === 1 && attr(node, TAG.SPACING) === null) state.box.style.setProperty("gap", px(16));
    this.children(state.box, tree, node.children.slice(1), direction, node, null);
    state.chosen = radio.a;
    for (const option of radioOptions(dom)) option.__punk.control.name = state.group;
    this.markRadio(dom);
    this.radioStop(dom);
  }

  /** A radio option: the browser's own radio button, and its label. */
  radioOption(dom, tree, node) {
    const state = dom.__punk;
    state.same = attr(node, TAG.CHECKED).a === 1;
    const current = state.control.nextElementSibling;
    const drawn = this.patch(current !== null && current.__punk !== undefined ? current : null, tree, node.children[0], "row", null);
    if (current !== drawn) {
      current?.remove();
      dom.append(drawn);
    }
  }

  /** Shows what the app says is chosen, also after the browser marked what was clicked. */
  markRadio(group) {
    radioOptions(group).forEach((option, k) => {
      option.__punk.control.checked = k === group.__punk.chosen;
    });
  }

  /**
   * Makes a radio group one stop for Tab: the option that has the focus, or
   * else the chosen one, or the first. Browsers differ when none is chosen.
   */
  radioStop(group, inside = true) {
    const options = radioOptions(group);
    const focused = inside ? options.findIndex((o) => o.__punk.control === this.doc.activeElement) : -1;
    const stop = focused >= 0 ? focused : Math.max(group.__punk.chosen, 0);
    options.forEach((o, k) => {
      o.__punk.control.tabIndex = k === stop ? 0 : -1;
    });
  }

  /** An arrow in a radio group: to the next option or the one before, round the ends, and choose it. */
  moveRadio(option, by) {
    const options = radioOptions(punkParent(option, this.root));
    const next = options[(options.indexOf(option) + by + options.length) % options.length];
    next.__punk.control.focus();
    this.selectRadio(next);
  }

  /** The person chose `option`: a message, unless its value is chosen already. */
  selectRadio(option) {
    this.markRadio(punkParent(option, this.root));
    const { select, same } = option.__punk;
    if (!same && select !== null) this.event(select, "", false);
  }

  /** An input's label: a real `<label for>`, or an `aria-label` for `labelHidden`. */
  label(dom, tree, at, position, label) {
    const state = dom.__punk;
    // A radio group is named itself, and its label is beside its options.
    const control = state.control ?? state.box;
    const named = state.control ?? dom;
    dom.style.setProperty("flex-direction", position === 2 ? "column" : "row");
    dom.classList.toggle("punk-label-above", position === 2);
    dom.classList.toggle("punk-label-first", position === 0 || position === 2);
    if (position === 3) {
      state.label.hidden = true;
      named.setAttribute("aria-label", label === null ? "" : label.text);
      named.removeAttribute("aria-labelledby");
      state.label.replaceChildren();
    } else {
      state.label.hidden = false;
      named.removeAttribute("aria-label");
      if (state.kind === KIND.RADIO_GROUP) named.setAttribute("aria-labelledby", state.label.id);
      const current = state.label.firstElementChild;
      const drawn = this.patch(current !== null && current.__punk !== undefined ? current : null, tree, at, "row", null);
      if (state.label.firstElementChild !== drawn || state.label.childElementCount !== 1) state.label.replaceChildren(drawn);
    }
    // The label before or after the control.
    const first = position === 0 || position === 2 ? state.label : control;
    if (dom.firstChild !== first) dom.insertBefore(first, dom.firstChild);
  }

  /** `Element.table`: a CSS grid whose columns come from the header cells' widths. */
  table(dom, tree, node) {
    const rows = node.children;
    const header = rows.length > 0 ? tree[rows[0]] : null;
    const columns = header === null ? [] : header.children.map((c) => {
      const w = attr(tree[c], TAG.WIDTH);
      if (w === null || w.a === 0) return "max-content";
      if (w.a === 1) return `minmax(0, ${w.b}fr)`;
      return px(w.b);
    });
    dom.style.setProperty("display", "grid");
    dom.style.setProperty("grid-template-columns", columns.join(" ") || "none");
    const existing = [...dom.children].filter((c) => c.__punk !== undefined && c.__punk.kind !== KIND.NEARBY);
    const drawn = rows.map((r, k) => {
      const row = this.patch(existing[k] ?? null, tree, r, "column", node);
      row.style.setProperty("display", "contents");
      return row;
    });
    let at = null;
    for (const el of drawn) {
      const next = at === null ? dom.firstChild : at.nextSibling;
      if (next !== el) dom.insertBefore(el, next);
      at = el;
    }
    for (const c of existing) if (!drawn.includes(c)) c.remove();
  }

  /** Nearby elements: absolutely placed against the node's border box. */
  nearby(dom, tree, node) {
    const existing = [...dom.children].filter((c) => c.__punk !== undefined && c.__punk.kind === KIND.NEARBY);
    const drawn = node.nearby.map(([placement, wrapper], k) => {
      const el = this.patch(existing[k] ?? null, tree, wrapper, "column", node);
      el.dataset.placement = PLACEMENT[placement];
      return el;
    });
    for (const el of drawn) if (el.parentNode !== dom || el !== dom.lastChild) dom.append(el);
    for (const c of existing) if (!drawn.includes(c)) c.remove();
  }

  /** What `Cmd.focus`, `Cmd.blur`, `Cmd.scrollTo`, `Http`, `Nav`, `Storage` and `Clipboard` ask. */
  command(cmd) {
    if (cmd.kind === 5) {
      this.request?.(cmd.arg);
    } else if (cmd.kind >= 11 && cmd.kind <= 13) {
      this.store?.command(cmd.kind, cmd.arg);
    } else if (cmd.kind === 14) {
      this.zone?.(cmd.arg);
    } else if (cmd.kind === 15) {
      this.clipboard?.(cmd.arg);
    } else if (cmd.kind >= 6 && cmd.kind <= 8) {
      this.nav?.command(cmd.kind, cmd.arg);
    } else if (cmd.kind === 9) {
      this.doc.defaultView.scrollTo(0, 0);
    } else if (cmd.kind === 10) {
      const id = domId(cmd.arg);
      const target = id === null ? null : this.doc.getElementById(id);
      if (target !== null && this.root.contains(target)) target.scrollIntoView({ block: "start" });
    } else if (cmd.kind === 3) {
      const id = domId(cmd.arg);
      const target = id === null ? null : this.doc.getElementById(id);
      if (target !== null && this.root.contains(target)) {
        if (target.__punk?.kind === KIND.RADIO_GROUP) focusables(target)[0]?.focus();
        else target.focus();
      }
    } else if (cmd.kind === 4) {
      const active = this.doc.activeElement;
      if (active !== null && this.root.contains(active)) active.blur();
    }
  }

  /** The element of the app that `target` belongs to (an input's wrapper for its control). */
  ownerOf(target) {
    for (let el = target; el !== null && el !== this.root; el = el.parentElement) {
      if (el.__punk !== undefined) return el;
    }
    return null;
  }

  /** The `onKey` handlers of `target` and its ancestors, nearest first. */
  keyHandlers(target) {
    const out = [];
    for (let el = target; el !== null && el !== this.root; el = el.parentElement) {
      if (el.__punk !== undefined && el.__punk.key !== null) out.push(el.__punk.key);
    }
    return out;
  }
}
