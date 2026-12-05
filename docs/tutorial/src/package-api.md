# Package documentation

Run `punk docs` in a package directory to write its public API as Markdown.
The command reads the package's exposed modules and their public
declarations. Doc comments (`{-| … -}`) belong directly above the public
type or function annotation. A comment before the module header describes
the whole module.

```sh
punk docs > API.md
```

For packages that declare their exposed modules in a standalone package
header, pass that header to the command. The sample API page was generated
from the tagged [punk-jwt v0.1.0](https://github.com/eelcoh/punk-jwt/tree/v0.1.0)
sources.

```sh
punk docs /path/to/punk-jwt/src/main.roc
```

## Try the JSON encoder

This example uses the JSON package snapshot that ships with this version of
the tutorial. The browser editor exposes its modules as `Encode` and `Value`.

```elm
{{#include ../browser/JsonExample.punk}}
```

```json
{{#include ../browser/JsonExample.out}}
```

<div hidden data-punk-editor="example">
  <button type="button">Edit example</button>
  <span role="status"></span>
</div>
<script type="module" src="browser/editor.mjs"></script>
