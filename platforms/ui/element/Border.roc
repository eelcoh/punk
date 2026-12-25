import Element

## A frame around an element, as elm-ui's `Border`, with a title as a punk
## addition. The terminal draws a one-cell frame for any width of 1 or more.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Border := [].{
    ## The frame's width in pixels.
    width : I64 -> Element.Attribute(msg)
    width = |n| Element.attribute(40, Element.clamp(n, 0, 1024), 0, "")

    ## A width per side (the terminal draws a side of 1 or more as a line);
    ## the wire packs top and right in one number, bottom and left in the
    ## other, as `Element.paddingEach`.
    width_each : { bottom : I64, left : I64, right : I64, top : I64 } -> Element.Attribute(msg)
    width_each = |w| Element.attribute(
        44,
        Element.clamp(w.top, 0, 1024) * 2097152 + Element.clamp(w.right, 0, 1024),
        Element.clamp(w.bottom, 0, 1024) * 2097152 + Element.clamp(w.left, 0, 1024),
        "",
    )

    ## The width of the left and right sides, then of the top and bottom.
    width_xy : I64, I64 -> Element.Attribute(msg)
    width_xy = |y, x| width_each({ top: y, right: x, bottom: y, left: x })

    ## The line style; the terminal draws dashes and dots with box
    ## characters.
    solid : () -> Element.Attribute(msg)
    solid = || Element.attribute(45, 0, 0, "")

    dashed : () -> Element.Attribute(msg)
    dashed = || Element.attribute(45, 1, 0, "")

    dotted : () -> Element.Attribute(msg)
    dotted = || Element.attribute(45, 2, 0, "")

    ## A shadow behind the element (the browser only).
    shadow : { blur : F64, color : Element.Color, offset : (F64, F64), size : F64 } -> Element.Attribute(msg)
    shadow = |s| box_shadow(0, s.offset.0, s.offset.1, s.size, s.blur, s.color)

    ## A shadow inside the element (the browser only).
    inner_shadow : { blur : F64, color : Element.Color, offset : (F64, F64), size : F64 } -> Element.Attribute(msg)
    inner_shadow = |s| box_shadow(1, s.offset.0, s.offset.1, s.size, s.blur, s.color)

    ## A shadow of this size all around, blurred twice as far (the browser
    ## only).
    glow : F64, Element.Color -> Element.Attribute(msg)
    glow = |size, c| box_shadow(0, 0.0, 0.0, size, size * 2.0, c)

    inner_glow : F64, Element.Color -> Element.Attribute(msg)
    inner_glow = |size, c| box_shadow(1, 0.0, 0.0, size, size * 2.0, c)

    box_shadow : I64, F64, F64, F64, F64, Element.Color -> Element.Attribute(msg)
    box_shadow = |inset, x, y, size, blur, c| Element.attribute(
        46,
        Element.color_value(c),
        inset,
        "${Element.whole(x).to_str()},${Element.whole(y).to_str()},${Element.whole(size).to_str()},${Element.clamp(Element.whole(blur), 0, 1048576).to_str()}",
    )

    color : Element.Color -> Element.Attribute(msg)
    color = |c| Element.attribute(41, Element.color_value(c), 0, "")

    ## Rounded corners with this radius in pixels.
    rounded : I64 -> Element.Attribute(msg)
    rounded = |n| Element.attribute(42, Element.clamp(n, 0, 1024), 0, "")

    ## A title in the top of the frame.
    title : Str -> Element.Attribute(msg)
    title = |t| Element.attribute(43, 0, 0, t)
}
