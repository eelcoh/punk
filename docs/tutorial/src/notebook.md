# punk-lang notebook prototype

Cells share a Punk module. The first cell defines `first` and the second uses
it to compute `result`. **Run all** evaluates the notebook. **Run to here**
evaluates a cell and the ones above it, without reading later cells. In a
cell editor, **Ctrl+Enter** or **⌘+Enter** does the same.

Use **Add cell** for a new definition. Enter the value you want displayed in
**Result name**, such as `total` or `grand_total`. Leave it blank for a cell
that only defines helpers. **Remove** deletes the cell and clears its output.

Enable **Rerun after edits** to evaluate all cells when you pause typing.
Editing or removing a cell clears the old results immediately.

<div hidden data-punk-editor="notebook">
  <button type="button">Open notebook</button>
  <span role="status"></span>
</div>
<script type="module" src="browser/editor.mjs"></script>
