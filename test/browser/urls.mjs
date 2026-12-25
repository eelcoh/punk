// The shim's URL rule for links and images (browser.mjs `checkUrl`)
// against the cases the compiler's rule passes too (src/punk/url_cases.json,
// ADR 0027 amendment "links and images", #364). Runs in Node:
// `node test/browser/urls.mjs` from the repository's root.
import { readFileSync } from "node:fs";
import { checkUrl, MAX_URL } from "../../platforms/browser/shim/browser.mjs";

const table = JSON.parse(readFileSync(new URL("../../src/punk/url_cases.json", import.meta.url), "utf8"));
const policy = { links: table.links, mailto: table.mailto, images: table.images };
const failures = [];
for (const c of table.cases) {
  const href = checkUrl(c.url, c.use, policy, table.base);
  if ((href !== null) !== c.ok) failures.push(`${c.use} ${JSON.stringify(c.url)}: want ${c.ok}, got ${href}`);
  else if (c.ok && c.href !== undefined && href !== c.href) failures.push(`${c.use} ${JSON.stringify(c.url)}: want href ${c.href}, got ${href}`);
}
const noMail = { links: table.links, mailto: false, images: table.images };
if (checkUrl("mailto:a@b.example", "link", noMail, table.base) !== null) failures.push("mailto: without mailto = true");
if (checkUrl("a".repeat(MAX_URL), "link", policy, table.base) === null) failures.push(`a URL of ${MAX_URL} bytes`);
if (checkUrl("a".repeat(MAX_URL + 1), "link", policy, table.base) !== null) failures.push(`a URL of ${MAX_URL + 1} bytes`);
if (checkUrl("\u00e9".repeat(MAX_URL / 2 + 1), "link", policy, table.base) !== null) failures.push("a URL over the limit in UTF-8 bytes");
if (checkUrl("#x", "link", policy, "not a url") !== null) failures.push("a page without an address");
if (failures.length > 0) {
  console.error(failures.join("\n"));
  process.exit(1);
}
console.log(`urls.mjs: ${table.cases.length} cases pass`);
