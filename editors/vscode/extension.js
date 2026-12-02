// punk-lang for VS Code: `punk fmt` as the formatter of .punk files, and the
// problems of `punk check --json` as diagnostics. Plain JavaScript without
// dependencies, so there is nothing to build.

const vscode = require("vscode");
const { execFile } = require("child_process");
const path = require("path");
const { provideQuickFixes, forgetFixes } = require("./quickfix");

const SEVERITY = {
  error: vscode.DiagnosticSeverity.Error,
  warning: vscode.DiagnosticSeverity.Warning,
  info: vscode.DiagnosticSeverity.Information,
};

function punkCommand(uri) {
  const configured = vscode.workspace.getConfiguration("punk", uri).get("path") || "punk";
  // A relative path such as `zig-out/bin/punk` is relative to the workspace folder.
  if (configured.includes("/") && !path.isAbsolute(configured)) {
    const folder = vscode.workspace.getWorkspaceFolder(uri);
    if (folder) return path.join(folder.uri.fsPath, configured);
  }
  return configured;
}

function run(command, args, cwd, input) {
  return new Promise((resolve) => {
    const child = execFile(command, args, { cwd, maxBuffer: 16 * 1024 * 1024, timeout: 60_000 }, (error, stdout, stderr) => {
      resolve({ error, stdout, stderr });
    });
    if (input !== undefined) {
      // If the process exits before reading the buffer, execFile reports the failure.
      child.stdin.on("error", () => {});
      child.stdin.end(input);
    }
  });
}

function notFound(result, command, output) {
  if (result.error && result.error.code === "ENOENT") {
    output.appendLine(`punk-lang: '${command}' not found. Install punk or set "punk.path".`);
    return true;
  }
  return false;
}

// Pass the buffer on stdin and its path separately so imports resolve on disk.
async function format(document, output) {
  const command = punkCommand(document.uri);
  const dir = vscode.workspace.workspaceFolders?.[0]?.uri.fsPath ?? process.cwd();
  const file = path.isAbsolute(document.fileName) && document.fileName.endsWith(".punk")
    ? document.fileName
    : path.join(dir, "Untitled.punk");
  const version = document.version;
  const source = document.getText();
  const result = await run(command, ["fmt", "--stdin", "--path", file], undefined, source);
  if (notFound(result, command, output)) return [];
  if (result.error) {
    output.appendLine(`punk fmt failed:\n${result.stderr || result.error.message}`);
    return [];
  }
  if (document.version !== version || result.stdout === source) return [];
  const all = new vscode.Range(document.positionAt(0), document.positionAt(source.length));
  return [vscode.TextEdit.replace(all, result.stdout)];
}

function toDiagnostic(problem) {
  const line = Math.max((problem.line || 1) - 1, 0);
  const column = Math.max((problem.column || 1) - 1, 0);
  const endLine = Math.max((problem.endLine || problem.line || 1) - 1, line);
  let endColumn = Math.max((problem.endColumn || problem.column || 1) - 1, 0);
  if (endLine === line && endColumn <= column) endColumn = column + 1;
  const range = new vscode.Range(line, column, endLine, endColumn);
  const message = problem.title && !problem.message.startsWith(problem.title)
    ? `${problem.title}: ${problem.message}`
    : problem.message;
  const diagnostic = new vscode.Diagnostic(range, message, SEVERITY[problem.severity] ?? vscode.DiagnosticSeverity.Error);
  diagnostic.source = "punk";
  if (problem.code) diagnostic.code = problem.code;
  return diagnostic;
}

// Checks the file on disk (the saved version), from its own folder, so that
// the relative paths in its header and imports resolve.
const checkSeq = new Map();
const relatedFiles = new Map();
const fixesByFile = new Map();

async function check(document, diagnostics, output) {
  if (document.languageId !== "punk" || document.uri.scheme !== "file") return;
  const key = document.fileName;
  const baseDir = path.dirname(key);
  const seq = (checkSeq.get(key) || 0) + 1;
  checkSeq.set(key, seq);
  const command = punkCommand(document.uri);
  const result = await run(command, ["check", "--json", key], baseDir);
  if (checkSeq.get(key) !== seq) return;
  if (notFound(result, command, output)) return;
  let report;
  try {
    report = JSON.parse(result.stdout);
  } catch {
    output.appendLine(`punk check gave no JSON:\n${result.stdout}${result.stderr}`);
    return;
  }
  const byFile = new Map();
  const nextFixes = new Map();
  for (const problem of report.problems || []) {
    const file = problem.file ? path.resolve(baseDir, problem.file) : key;
    const diagnostic = toDiagnostic(problem);
    if (!byFile.has(file)) byFile.set(file, []);
    byFile.get(file).push(diagnostic);
    if (problem.fix) {
      if (!nextFixes.has(file)) nextFixes.set(file, []);
      nextFixes.get(file).push({ diagnostic, fix: problem.fix, baseDir });
    }
  }
  diagnostics.set(document.uri, byFile.get(key) || []);
  if (nextFixes.has(key)) fixesByFile.set(key, nextFixes.get(key));
  else fixesByFile.delete(key);

  const nextRelated = new Set();
  for (const [file, list] of byFile) {
    if (file !== key) {
      diagnostics.set(vscode.Uri.file(file), list);
      if (nextFixes.has(file)) fixesByFile.set(file, nextFixes.get(file));
      else fixesByFile.delete(file);
      nextRelated.add(file);
    }
  }
  for (const oldFile of relatedFiles.get(key) || []) {
    if (!nextRelated.has(oldFile)) {
      diagnostics.delete(vscode.Uri.file(oldFile));
      fixesByFile.delete(oldFile);
    }
  }
  relatedFiles.set(key, nextRelated);
}

function activate(context) {
  const output = vscode.window.createOutputChannel("punk-lang");
  const diagnostics = vscode.languages.createDiagnosticCollection("punk");
  context.subscriptions.push(output, diagnostics);

  context.subscriptions.push(
    vscode.languages.registerDocumentFormattingEditProvider("punk", {
      provideDocumentFormattingEdits: (document) => format(document, output),
    }),
    vscode.languages.registerCodeActionsProvider(
      "punk",
      {
        provideCodeActions: (document, range) => provideQuickFixes(vscode, document, range, fixesByFile),
      },
      { providedCodeActionKinds: [vscode.CodeActionKind.QuickFix] },
    ),
    vscode.workspace.onDidSaveTextDocument((document) => {
      if (vscode.workspace.getConfiguration("punk", document.uri).get("checkOnSave")) {
        check(document, diagnostics, output);
      }
    }),
    vscode.workspace.onDidOpenTextDocument((document) => {
      if (vscode.workspace.getConfiguration("punk", document.uri).get("checkOnSave")) {
        check(document, diagnostics, output);
      }
    }),
    // A fix is only valid for the text `punk check` read; once the buffer
    // changes (also by applying a fix) its positions may be stale. An
    // insertion has an empty `oldText`, so the check in quickfix.js can't
    // catch that: drop the file's fixes until the next check.
    vscode.workspace.onDidChangeTextDocument((event) => {
      if (event.contentChanges.length > 0) forgetFixes(fixesByFile, event.document.fileName);
    }),
    vscode.workspace.onDidCloseTextDocument((document) => {
      diagnostics.delete(document.uri);
      relatedFiles.delete(document.fileName);
      fixesByFile.delete(document.fileName);
      checkSeq.delete(document.fileName);
    }),
    vscode.commands.registerCommand("punk.check", () => {
      const editor = vscode.window.activeTextEditor;
      if (editor) check(editor.document, diagnostics, output);
    }),
  );
}

function deactivate() {}

module.exports = { activate, deactivate, toDiagnostic };
