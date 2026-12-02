// Pure Quick Fix helpers for `punk check --json` fixes.
// Kept free of a top-level `require("vscode")` so `test/run.mjs` can test them
// directly under Node.js without a VS Code extension host.

const path = require("path");

/**
 * Converts a 1-based UTF-8 byte column on `lineText` (as emitted by
 * `punk check --json`) into a 0-based UTF-16 code-unit offset for VS Code.
 */
function byteColToUtf16(lineText, col1) {
  const byteOffset = Math.max((col1 || 1) - 1, 0);
  const buf = Buffer.from(lineText, "utf8");
  if (byteOffset >= buf.length) return lineText.length;
  return buf.subarray(0, byteOffset).toString("utf8").length;
}

/**
 * Converts a single `punk check --json` edit to a VS Code Range on `document`.
 */
function editRange(vscode, document, edit) {
  const startLine = Math.max((edit.line || 1) - 1, 0);
  const endLine = Math.max((edit.endLine || edit.line || 1) - 1, startLine);
  const startLineText = startLine < document.lineCount ? document.lineAt(startLine).text : "";
  const endLineText = endLine < document.lineCount ? document.lineAt(endLine).text : "";
  const startChar = byteColToUtf16(startLineText, edit.column);
  const endChar = byteColToUtf16(endLineText, edit.endColumn ?? edit.column);
  return new vscode.Range(startLine, startChar, endLine, endChar);
}

/**
 * Builds a VS Code Quick Fix CodeAction from a `{ diagnostic, fix, baseDir }`
 * entry, or returns `null` if the fix is empty, targets another file, or no
 * longer matches the document's current text (`oldText`).
 */
function toFixAction(vscode, document, entry) {
  const { diagnostic, fix, baseDir } = entry;
  if (!fix || !fix.title || !Array.isArray(fix.edits) || fix.edits.length === 0) return null;

  const workspaceEdit = new vscode.WorkspaceEdit();
  for (const edit of fix.edits) {
    const targetFile = edit.file ? path.resolve(baseDir, edit.file) : document.fileName;
    if (targetFile !== document.fileName) return null;

    const range = editRange(vscode, document, edit);
    if (typeof edit.oldText === "string" && document.getText(range) !== edit.oldText) {
      return null;
    }
    workspaceEdit.replace(document.uri, range, edit.newText ?? "");
  }

  const action = new vscode.CodeAction(fix.title, vscode.CodeActionKind.QuickFix);
  action.diagnostics = [diagnostic];
  action.isPreferred = true;
  action.edit = workspaceEdit;
  return action;
}

/**
 * Returns Quick Fix actions for all recorded fixes on `document` whose
 * diagnostic range intersects `range`.
 */
function provideQuickFixes(vscode, document, range, fixesByFile) {
  const entries = fixesByFile.get(document.fileName);
  if (!entries || entries.length === 0) return [];
  const actions = [];
  for (const entry of entries) {
    if (range && entry.diagnostic.range && !entry.diagnostic.range.intersection(range)) {
      continue;
    }
    const action = toFixAction(vscode, document, entry);
    if (action) actions.push(action);
  }
  return actions;
}

/**
 * Drops the recorded fixes of `fileName`, for when its buffer changed after
 * the check that produced them.
 */
function forgetFixes(fixesByFile, fileName) {
  fixesByFile.delete(fileName);
}

module.exports = { byteColToUtf16, editRange, toFixAction, provideQuickFixes, forgetFixes };
