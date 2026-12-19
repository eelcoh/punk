import Element
import Font
import Background
import Border

## Deprecated: use `Element` (ADR 0027). `View` stays for one release as a
## thin layer that builds an `Element`, so a view written with it keeps
## drawing the same; `view : Model -> View` reads as
## `view : Model -> Element msg`.
##
## What the screen shows: text, a list with a highlighted line, a frame with
## a title around a view, or views above or beside each other:
##
##     view : Model -> View
##     view model =
##         View.column
##             [ View.height 1 (View.text "Library")
##             , View.block "Books" (View.list model.selected (List.map bookLine model.books))
##             , View.height 1 (View.paragraph [ [ View.span [ View.fg Yellow ] model.status ] ])
##             ]
##
## In a `column` each view without a `height` gets an equal share of what is
## left; in a `row` the same holds for `width`.
##
## (In this file the arguments are in Roc's order: the view a function works
## on comes first. punk passes it last, so `View.block "Books" v` is
## `block(v, "Books")` here.)
View := [].{
    ## What punk's `View` stands for: an element without events, of any
    ## message.
    Of(msg) : Element(msg)

    ## A line of text: spans, each with its own style.
    Line : List(Span)

    ## A piece of text with one style.
    Span : { attrs : List(Attr), text : Str }

    ## How a span looks.
    Attr : [Bold, Dim, Italic, Underline, Reversed, Fg(Color), Bg(Color)]

    ## The terminal's sixteen colours.
    Color : [
        Black,
        Red,
        Green,
        Yellow,
        Blue,
        Magenta,
        Cyan,
        Gray,
        DarkGray,
        LightRed,
        LightGreen,
        LightYellow,
        LightBlue,
        LightMagenta,
        LightCyan,
        White,
    ]

    ## Nothing.
    empty : () -> Element(msg)
    empty = || Element.none()

    ## Plain text, one line per line of the text.
    text : Str -> Element(msg)
    text = |t| paragraph(List.map(Str.split_on(t, "\n"), |l| [plain(l)]))

    ## Lines of styled spans, cut where they don't fit.
    paragraph : List(Line) -> Element(msg)
    paragraph = |lines| Element.column(List.map(lines, line), [Element.width(Element.fill), Element.height(Element.fill)])

    ## A list of lines with one highlighted, scrolled so that it is in sight.
    ## The first line is 0; a number outside the list highlights nothing.
    list : List(Line), I64 -> Element(msg)
    list = |lines, selected| Element.column(
        List.map_with_index(
            lines,
            |l, i| if i.to_i64_wrap() == selected Element.el(line(l), [Element.width(Element.fill), Element.in_view(), Background.color({ red: 255, green: 255, blue: 255 }), Font.color({ red: 0, green: 0, blue: 0 })]) else line(l),
        ),
        [Element.width(Element.fill), Element.height(Element.fill), Element.scrollbar_y()],
    )

    ## These views above each other.
    column : List(Element(msg)) -> Element(msg)
    column = |views| Element.column(views, [Element.width(Element.fill), Element.height(Element.fill)])

    ## These views beside each other.
    row : List(Element(msg)) -> Element(msg)
    row = |views| Element.row(views, [Element.width(Element.fill), Element.height(Element.fill)])

    ## This many rows high, in a `column`.
    height : Element(msg), I64 -> Element(msg)
    height = |view, n| Element.el(view, [Element.width(Element.fill), Element.height(Element.px(Element.clamp(n, 0, 65536) * 16))])

    ## This many columns wide, in a `row`.
    width : Element(msg), I64 -> Element(msg)
    width = |view, n| Element.el(view, [Element.height(Element.fill), Element.width(Element.px(Element.clamp(n, 0, 131072) * 8))])

    ## A frame with a title around the view.
    block : Element(msg), Str -> Element(msg)
    block = |view, title| Element.el(view, [Element.width(Element.fill), Element.height(Element.fill), Border.width(1), Border.title(title)])

    ## A span: `View.span [View.bold, View.fg Yellow] "text"` in punk.
    span : Str, List(Attr) -> Span
    span = |t, attrs| { attrs, text: t }

    ## A span without a style.
    plain : Str -> Span
    plain = |t| { attrs: [], text: t }

    bold : Attr
    bold = Bold

    dim : Attr
    dim = Dim

    italic : Attr
    italic = Italic

    underline : Attr
    underline = Underline

    reversed : Attr
    reversed = Reversed

    ## The text's colour: `View.fg Yellow`.
    fg : Color -> Attr
    fg = |c| Fg(c)

    ## The colour behind the text.
    bg : Color -> Attr
    bg = |c| Bg(c)

    line : Line -> Element(msg)
    line = |spans| Element.row(List.map(spans, span_element), [])

    span_element : Span -> Element(msg)
    span_element = |s| Element.el(Element.text(s.text), List.join_map(s.attrs, attribute))

    attribute : Attr -> List(Element.Attribute(msg))
    attribute = |attr| match attr {
        Bold => [Font.bold()]
        Dim => [Font.color({ red: 128, green: 128, blue: 128 })]
        Italic => [Font.italic()]
        Underline => [Font.underline()]
        Reversed => [Background.color({ red: 255, green: 255, blue: 255 }), Font.color({ red: 0, green: 0, blue: 0 })]
        Fg(c) => [Font.color(rgb(c))]
        Bg(c) => [Background.color(rgb(c))]
    }

    ## The terminal's sixteen colours, as xterm draws them.
    rgb : Color -> Element.Color
    rgb = |c| match c {
        Black => { red: 0, green: 0, blue: 0 }
        Red => { red: 205, green: 0, blue: 0 }
        Green => { red: 0, green: 205, blue: 0 }
        Yellow => { red: 205, green: 205, blue: 0 }
        Blue => { red: 0, green: 0, blue: 238 }
        Magenta => { red: 205, green: 0, blue: 205 }
        Cyan => { red: 0, green: 205, blue: 205 }
        Gray => { red: 229, green: 229, blue: 229 }
        DarkGray => { red: 127, green: 127, blue: 127 }
        LightRed => { red: 255, green: 0, blue: 0 }
        LightGreen => { red: 0, green: 255, blue: 0 }
        LightYellow => { red: 255, green: 255, blue: 0 }
        LightBlue => { red: 92, green: 92, blue: 255 }
        LightMagenta => { red: 255, green: 0, blue: 255 }
        LightCyan => { red: 0, green: 255, blue: 255 }
        White => { red: 255, green: 255, blue: 255 }
    }
}
