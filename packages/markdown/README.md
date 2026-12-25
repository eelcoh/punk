# markdown: Markdown as punk data

A CommonMark subset, read into blocks by pure punk code, and drawn by a
renderer the app writes (#366). It comes with punk: add
`Markdown = "markdown"` under `[packages]` in `punk.toml`.

```punk
import Markdown.Block as Markdown exposing (Inline)
import Markdown.Renderer as Renderer

view model =
    Element.column [Element.spacing 12]
        (Renderer.render renderer (Markdown.parse model.text))

renderer : Renderer.Renderer (Element Msg)
renderer =
    { heading = fn level children = Element.paragraph [Font.size (32 - 4 * level), Font.bold] children
    , paragraph = fn children = Element.paragraph [] children
    , codeBlock = fn language code = Element.column [Font.family ["monospace"]] (List.map Element.text (String.lines code))
    , blockQuote = fn children = Element.column [Element.paddingXY 12 0] children
    , bulletList = fn items = Element.column [] (List.map (fn item = Element.row [Element.spacing 8] [Element.text "•", Element.column [] item]) items)
    , orderedList = fn first items = ...
    , thematicBreak = Element.el [Element.width Element.fill, Border.widthEach { top = 1, right = 0, bottom = 0, left = 0 }] Element.none
    , inline = fn run = Element.el (if run.strong then [Font.bold] else []) (Element.text run.text)
    }
```

| Module | What |
|--------|------|
| `Block` | `Block` (`Heading Int (List Inline)`, `Paragraph`, `CodeBlock language code`, `BlockQuote`, `BulletList`, `OrderedList first items`, `ThematicBreak`), `Inline` (`{ text, emphasis, strong, code, link : Maybe Str }`), `parse : Str -> List Block` |
| `Renderer` | `Renderer view` (a record with a function per kind of block, and `inline` per run of text), `render : Renderer view -> List Block -> List view` |

It reads paragraphs, ATX and setext headings, emphasis and strong text
(`*`, `_`), code spans, links (`[text](url)`, `<https://...>`), fenced code
blocks with a language, block quotes, bullet and ordered lists (nested),
thematic breaks, backslash escapes and a few entities (`&amp;` and so on).
It doesn't read HTML (it stays text), images (their text is shown),
reference links, indented code, tables or hard line breaks. Any text
parses. Nesting stops at 16 levels, so hostile input can't exhaust the
stack.

Why a renderer: a package doesn't see the platform, so it can't make an
`Element` itself. The view holds only what the renderer makes, so a
document can't add markup, script or style to a page. A link's address is
in `run.link`; until punk has links (#364), show it as styled text.

`examples/markdown-preview` is a browser app with a live preview;
`test/markdown` has the tests (`punk test` there).
