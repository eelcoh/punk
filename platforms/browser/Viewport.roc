import Sub

## The size of the page's window (ADR 0030, amendment), for an app that
## shows something else on a phone than on a wide screen:
##
##     type Msg
##         = Resized { width : Int, height : Int }
##
##     subscriptions _ =
##         Viewport.onResize Resized
##
##     view model =
##         if model.width < 600 then viewPhone model else viewWide model
##
## (In this file the arguments are in Roc's order, as in `Cmd.roc`.)
Viewport := [].{

    ## The size, in CSS pixels and without the scroll bar: once when the
    ## subscription becomes active (at the start, before the browser shows
    ## the page, or when `subscriptions` returns it again after it
    ## stopped), and after every change of the window while it is active,
    ## at most once per frame.
    on_resize : ({ height : I64, width : I64 } -> msg) -> Sub(msg)
    on_resize = |to_msg| Sub.on_resize(to_msg)
}
