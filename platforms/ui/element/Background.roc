import Element

## What is behind an element, as elm-ui's `Background`.
Background := [].{
    ## The colour behind the element and its children.
    color : Element.Color -> Element.Attribute(msg)
    color = |c| Element.attribute(30, Element.color_value(c), 0, "")
}
