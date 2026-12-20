import Element

## A frame around an element, as elm-ui's `Border`, with a title as a punk
## addition. The terminal draws a one-cell frame for any width of 1 or more.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Border := [].{
    ## The frame's width in pixels.
    width : I64 -> Element.Attribute(msg)
    width = |n| Element.attribute(40, Element.clamp(n, 0, 1024), 0, "")

    color : Element.Color -> Element.Attribute(msg)
    color = |c| Element.attribute(41, Element.color_value(c), 0, "")

    ## Rounded corners with this radius in pixels.
    rounded : I64 -> Element.Attribute(msg)
    rounded = |n| Element.attribute(42, Element.clamp(n, 0, 1024), 0, "")

    ## A title in the top of the frame.
    title : Str -> Element.Attribute(msg)
    title = |t| Element.attribute(43, 0, 0, t)
}
