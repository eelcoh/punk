import Element

## What an element does, as elm-ui's `Events`. An element with an event can
## get focus (Tab moves it); in the terminal Enter or Space on it is a click.
##
## (Arguments in Roc's order, as in `Element.roc`.)
Events := [].{
    on_click : msg -> Element.Attribute(msg)
    on_click = |msg| Element.event(50, Msg(msg))

    ## A key while the element or one inside it has focus. `Nothing` passes
    ## the key on, to the elements around it and then to `Sub.onKey`.
    on_key : (Element.Key -> [Just(msg), Nothing]) -> Element.Attribute(msg)
    on_key = |f| Element.event(51, Key(f))

    on_focus : msg -> Element.Attribute(msg)
    on_focus = |msg| Element.event(52, Msg(msg))

    on_lose_focus : msg -> Element.Attribute(msg)
    on_lose_focus = |msg| Element.event(53, Msg(msg))
}
