// Tests the TextMate grammar with the tokenizer VS Code itself uses
// (vscode-textmate and vscode-oniguruma): a few lines with the scopes they
// must get, and every .punk file in examples/ without an `invalid` scope.
//
//     npm ci && npm test        (from editors/vscode)

import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const vsctm = require("vscode-textmate");
const oniguruma = require("vscode-oniguruma");

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");
const repo = path.resolve(root, "../..");

const wasm = fs.readFileSync(require.resolve("vscode-oniguruma/release/onig.wasm"));
await oniguruma.loadWASM(wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength));

const registry = new vsctm.Registry({
  onigLib: Promise.resolve({
    createOnigScanner: (patterns) => new oniguruma.OnigScanner(patterns),
    createOnigString: (s) => new oniguruma.OnigString(s),
  }),
  loadGrammar: async (scope) => {
    if (scope !== "source.punk") return null;
    const file = path.join(root, "syntaxes/punk.tmLanguage.json");
    return vsctm.parseRawGrammar(fs.readFileSync(file, "utf8"), file);
  },
});
const grammar = await registry.loadGrammar("source.punk");

function tokenize(text) {
  let state = vsctm.INITIAL;
  const tokens = [];
  text.split("\n").forEach((line, number) => {
    const result = grammar.tokenizeLine(line, state);
    for (const t of result.tokens) {
      tokens.push({ line: number + 1, text: line.slice(t.startIndex, t.endIndex), scopes: t.scopes });
    }
    state = result.ruleStack;
  });
  return tokens;
}

let failures = 0;
function fail(message) {
  failures += 1;
  console.log(`FAIL ${message}`);
}

// [source, token text, a scope it must have] (the first token with that text).
const cases = [
  ['app [main!] { Platform: platform "../platforms/cli/main.roc" }', "app", "keyword.other.header.punk"],
  ['app [main!] { Platform: platform "../platforms/cli/main.roc" }', "platform", "keyword.other.header.punk"],
  ['app [main!] { Platform: platform "../platforms/cli/main.roc" }', "main!", "entity.name.function.effect.punk"],
  ["import Platform.Http exposing [Request, Response]", "import", "keyword.control.import.punk"],
  ["import Platform.Http exposing [Request, Response]", "exposing", "keyword.control.import.punk"],
  ["import Platform.Http exposing [Request, Response]", "Platform.Http", "entity.name.namespace.punk"],
  ["import Json.Decode as D", "as", "keyword.control.import.punk"],
  ["-- a comment", " a comment", "comment.line.double-dash.punk"],
  ["{- a {- nested -} block -}", " block ", "comment.block.punk"],
  ["{-| docs -}", " docs ", "comment.block.documentation.punk"],
  ["type alias Point = { x : Int }", "alias", "keyword.other.type.punk"],
  ["type alias Point = { x : Int }", "Point", "entity.name.type.punk"],
  ["type Shape = Circle Float | Rect Float Float", "Shape", "entity.name.type.punk"],
  ["type Shape = Circle Float | Rect Float Float", "Circle", "entity.name.type.punk"],
  ["add : Int -> Int -> Int", "add", "entity.name.function.punk"],
  ["add : Int -> Int -> Int", "->", "keyword.operator.arrow.punk"],
  ["double = fn n = n * 2", "fn", "keyword.other.function.punk"],
  ["double = fn n = n * 2", "double", "entity.name.function.punk"],
  ["add a b =", "add", "entity.name.function.punk"],
  ["main! () =", "main!", "entity.name.function.punk"],
  ["get (Ok x) d = x", "get", "entity.name.function.punk"],
  ["    case shape of", "case", "keyword.control.conditional.punk"],
  ["    case shape of", "of", "keyword.control.conditional.punk"],
  ["    if n < 0 then -1 else 1", "then", "keyword.control.conditional.punk"],
  ["    xs |> fold into 0 with add", "|>", "keyword.operator.pipe.punk"],
  ["    xs |> fold into 0 with add", "fold", "keyword.control.loop.punk"],
  ["    xs |> fold into 0 with add", "with", "keyword.control.loop.punk"],
  ["    total = try (count! x)", "try", "keyword.control.flow.punk"],
  ["    total = try (count! x)", "count!", "entity.name.function.effect.punk"],
  ["    Stdout.line! \"n = ${String.fromInt n}\"", "line!", "variable.function.punk"],
  ["    Stdout.line! \"n = ${String.fromInt n}\"", "${", "punctuation.section.interpolation.begin.punk"],
  ["    Stdout.line! \"n = ${String.fromInt n}\"", "fromInt", "variable.function.punk"],
  ["    Stdout.line! \"a\\nb\"", "\\n", "constant.character.escape.punk"],
  ["    x = 'a'", "'a'", "string.quoted.single.punk"],
  ["    x = 0xff + 1_000 + 3.14", "0xff", "constant.numeric.hex.punk"],
  ["    x = 0xff + 1_000 + 3.14", "1_000", "constant.numeric.integer.punk"],
  ["    x = 0xff + 1_000 + 3.14", "3.14", "constant.numeric.float.punk"],
  ["    List.map .name people", "name", "entity.name.function.accessor.punk"],
  ["    person.name", "name", "variable.other.member.punk"],
  ["    pair.0", "0", "variable.other.member.punk"],
  ["    a /= b && c", "/=", "keyword.operator.comparison.punk"],
  ["    xs ++ ys", "++", "keyword.operator.punk"],
  ["    ok = True", "True", "constant.language.boolean.punk"],
  ["table links : Link\n    key id\n    read everyone", "table", "keyword.other.table.punk"],
  ["table links : Link\n    key id\n    read everyone", "links", "entity.name.table.punk"],
  ["table links : Link\n    key id\n    read everyone", "key", "keyword.other.table.punk"],
  ["table links : Link\n    key id\n    read everyone", "everyone", "constant.language.policy.punk"],
  ["    var x = 1", "var", "invalid.deprecated.punk"],
];

for (const [source, text, scope] of cases) {
  const token = tokenize(source).find((t) => t.text === text);
  if (!token) fail(`${JSON.stringify(source)}: no token ${JSON.stringify(text)}`);
  else if (!token.scopes.includes(scope)) {
    fail(`${JSON.stringify(source)}: ${JSON.stringify(text)} is ${token.scopes.join(" ")}, not ${scope}`);
  }
}

// Every example: no `invalid` scope, and the grammar is back at the top level
// at the end of the file (no comment or string left open).
function punkFiles(dir) {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === "node_modules" || entry.name === "target" ? [] : punkFiles(file);
    return entry.name.endsWith(".punk") ? [file] : [];
  });
}

const files = [...punkFiles(path.join(repo, "examples")), ...punkFiles(path.join(repo, "packages"))];
for (const file of files) {
  const text = fs.readFileSync(file, "utf8");
  const tokens = tokenize(text);
  for (const t of tokens) {
    if (t.scopes.some((s) => s.startsWith("invalid"))) {
      fail(`${path.relative(repo, file)}:${t.line}: ${JSON.stringify(t.text)} is ${t.scopes.join(" ")}`);
    }
  }
  const last = tokens[tokens.length - 1];
  const open = last && last.scopes.find((s) => s.startsWith("comment.block") || s.startsWith("string"));
  if (open && last.text.trim() !== "") fail(`${path.relative(repo, file)}: ends inside ${open}`);
}

// Quick Fix helpers (editors/vscode/quickfix.js).
const { byteColToUtf16, provideQuickFixes, forgetFixes } = require("../quickfix.js");

class FakeRange {
  constructor(startLine, startChar, endLine, endChar) {
    this.start = { line: startLine, character: startChar };
    this.end = { line: endLine, character: endChar };
  }
  intersection(other) {
    const before =
      this.end.line < other.start.line ||
      (this.end.line === other.start.line && this.end.character < other.start.character);
    const after =
      other.end.line < this.start.line ||
      (other.end.line === this.start.line && other.end.character < this.start.character);
    return before || after ? undefined : this;
  }
}

class FakeWorkspaceEdit {
  constructor() {
    this.edits = [];
  }
  replace(uri, range, newText) {
    this.edits.push({ uri, range, newText });
  }
}

class FakeCodeAction {
  constructor(title, kind) {
    this.title = title;
    this.kind = kind;
  }
}

const fakeVscode = {
  Range: FakeRange,
  WorkspaceEdit: FakeWorkspaceEdit,
  CodeAction: FakeCodeAction,
  CodeActionKind: { QuickFix: "quickfix" },
};

function makeDoc(fileName, text) {
  const lines = text.split("\n");
  return {
    fileName,
    uri: `file://${fileName}`,
    lineCount: lines.length,
    lineAt: (n) => ({ text: lines[n] }),
    getText: (range) => {
      if (range.start.line === range.end.line) {
        return lines[range.start.line].slice(range.start.character, range.end.character);
      }
      const out = [lines[range.start.line].slice(range.start.character)];
      for (let l = range.start.line + 1; l < range.end.line; l++) out.push(lines[l]);
      out.push(lines[range.end.line].slice(0, range.end.character));
      return out.join("\n");
    },
  };
}

// UTF-8 byte column -> UTF-16 character index on a line with multi-byte characters.
if (byteColToUtf16("café = { x: 1 }", 12) !== 10) {
  fail(`byteColToUtf16 expected 10, got ${byteColToUtf16("café = { x: 1 }", 12)}`);
}

const docPath = path.join(root, "Main.punk");
const doc = makeDoc(docPath, "café = { x: 1 }\n");
const diag = { range: new FakeRange(0, 10, 0, 11) };
const fixEntry = {
  diagnostic: diag,
  baseDir: root,
  fix: {
    title: "Write '=' instead of ':'",
    edits: [{ file: "Main.punk", line: 1, column: 12, endLine: 1, endColumn: 13, oldText: ":", newText: "=" }],
  },
};
const fixesByFile = new Map([[docPath, [fixEntry]]]);

const actions = provideQuickFixes(fakeVscode, doc, new FakeRange(0, 10, 0, 10), fixesByFile);
if (actions.length !== 1 || actions[0].title !== "Write '=' instead of ':'" || actions[0].edit.edits[0].newText !== "=") {
  fail(`quickfix expected 1 matching action, got ${JSON.stringify(actions)}`);
}

// Non-overlapping cursor range produces no Quick Fix.
const noneOutside = provideQuickFixes(fakeVscode, doc, new FakeRange(0, 0, 0, 2), fixesByFile);
if (noneOutside.length !== 0) fail(`quickfix expected 0 actions outside diagnostic range, got ${noneOutside.length}`);

// Stale document (oldText no longer matches) is not offered.
const editedDoc = makeDoc(docPath, "café = { x= 1 }\n");
const noneStale = provideQuickFixes(fakeVscode, editedDoc, new FakeRange(0, 10, 0, 11), fixesByFile);
if (noneStale.length !== 0) fail(`quickfix expected 0 actions for stale buffer, got ${noneStale.length}`);

// An insertion (empty oldText) matches any buffer, so a change to the buffer
// must drop the file's fixes; otherwise applying it twice duplicates the import.
const importEntry = {
  diagnostic: { range: new FakeRange(2, 0, 2, 3) },
  baseDir: root,
  fix: {
    title: "Import Platform.Sql",
    edits: [{ file: "Main.punk", line: 2, column: 1, endLine: 2, endColumn: 1, oldText: "", newText: "import Platform.Sql\n" }],
  },
};
const importFixes = new Map([[docPath, [importEntry]]]);
const importDoc = makeDoc(docPath, "module X\nimport Platform.Sql\nbar = Sql.x\n");
if (provideQuickFixes(fakeVscode, importDoc, new FakeRange(2, 0, 2, 1), importFixes).length !== 1) {
  fail("quickfix expected the insertion fix before the buffer changed");
}
forgetFixes(importFixes, docPath);
if (provideQuickFixes(fakeVscode, importDoc, new FakeRange(2, 0, 2, 1), importFixes).length !== 0) {
  fail("quickfix expected no fixes after the buffer changed");
}

console.log(`${cases.length} cases, ${files.length} example files, quickfix checks, ${failures} failure(s)`);
process.exit(failures === 0 ? 0 : 1);
