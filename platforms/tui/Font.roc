import Element

## How text looks, as elm-ui's `Font`. The terminal has one font: `size` and
## `family` only matter in the browser.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Font := [].{
    bold : () -> Element.Attribute(msg)
    bold = || Element.attribute(20, 0, 0, "")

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

    ## The fonts to try, in order (the browser only).
    family : List(Str) -> Element.Attribute(msg)
    family = |names| Element.attribute(26, 0, 0, Str.join_with(names, ","))

    align_left : () -> Element.Attribute(msg)
    align_left = || Element.attribute(27, 0, 0, "")

    center : () -> Element.Attribute(msg)
    center = || Element.attribute(27, 1, 0, "")

    align_right : () -> Element.Attribute(msg)
    align_right = || Element.attribute(27, 2, 0, "")
}
