import Element

## How text looks, as elm-ui's `Font`. The terminal has one font: `size` and
## `family` only matter in the browser.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Font := [].{
    ## The weight, as CSS numbers: the terminal draws `semiBold` and up as
    ## bold and lighter weights as plain.
    bold : () -> Element.Attribute(msg)
    bold = || Element.attribute(20, 700, 0, "")

    hairline : () -> Element.Attribute(msg)
    hairline = || Element.attribute(20, 100, 0, "")

    extra_light : () -> Element.Attribute(msg)
    extra_light = || Element.attribute(20, 200, 0, "")

    light : () -> Element.Attribute(msg)
    light = || Element.attribute(20, 300, 0, "")

    regular : () -> Element.Attribute(msg)
    regular = || Element.attribute(20, 400, 0, "")

    medium : () -> Element.Attribute(msg)
    medium = || Element.attribute(20, 500, 0, "")

    semi_bold : () -> Element.Attribute(msg)
    semi_bold = || Element.attribute(20, 600, 0, "")

    extra_bold : () -> Element.Attribute(msg)
    extra_bold = || Element.attribute(20, 800, 0, "")

    heavy : () -> Element.Attribute(msg)
    heavy = || Element.attribute(20, 900, 0, "")

    italic : () -> Element.Attribute(msg)
    italic = || Element.attribute(21, 0, 0, "")

    underline : () -> Element.Attribute(msg)
    underline = || Element.attribute(22, 0, 0, "")

    strike : () -> Element.Attribute(msg)
    strike = || Element.attribute(23, 0, 0, "")

    ## The text's colour.
    color : Element.Color -> Element.Attribute(msg)
    color = |c| Element.attribute(24, Element.color_value(c), 0, "")

    ## The size in pixels (the browser only).
    size : I64 -> Element.Attribute(msg)
    size = |n| Element.attribute(25, Element.clamp(n, 1, 1024), 0, "")

    ## The fonts to try, in order (the browser only): a family of the
    ## app's `[fonts]` in punk.toml, or a generic one such as "monospace".
    family : List(Str) -> Element.Attribute(msg)
    family = |names| Element.attribute(26, 0, 0, Str.join_with(names, ","))

    ## Extra space between letters, in pixels (the browser only).
    letter_spacing : F64 -> Element.Attribute(msg)
    letter_spacing = |x| Element.attribute(28, Element.whole(x * 100.0), 0, "")

    ## Extra space between words, in pixels (the browser only).
    word_spacing : F64 -> Element.Attribute(msg)
    word_spacing = |x| Element.attribute(29, Element.whole(x * 100.0), 0, "")

    align_left : () -> Element.Attribute(msg)
    align_left = || Element.attribute(27, 0, 0, "")

    center : () -> Element.Attribute(msg)
    center = || Element.attribute(27, 1, 0, "")

    align_right : () -> Element.Attribute(msg)
    align_right = || Element.attribute(27, 2, 0, "")
}
