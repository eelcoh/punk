import Cmd
import Sub

## Routes from the page's fragment, the part after `#` (ADR 0030): the app
## learns the fragment from a subscription and changes it with commands, and
## the back and forward buttons work.
##
##     subscriptions _ =
##         Nav.onFragment Route        -- "/matches/12" for #/matches/12
##
##     update msg model =
##         case msg of
##             Route fragment -> ({ model | page = parseRoute fragment }, Cmd.none)
##             Open id -> (model, Nav.push ("/matches/" ++ String.fromInt id))
##
## A fragment is text without its `#`, percent-decoded; the page encodes it
## again when it writes the URL, so it never leaves its own document.
##
## (In this file the arguments are in Roc's order, as in `Cmd.roc`.)
Nav := [].{

    ## The fragment: once when the subscription becomes active (at the
    ## start, or when `subscriptions` returns it again after it stopped),
    ## and after every change while it is active: `Nav.push`,
    ## `Nav.replace`, the back and forward buttons, and a fragment typed
    ## into the address bar.
    on_fragment : (Str -> msg) -> Sub(msg)
    on_fragment = |to_msg| Sub.on_fragment(to_msg)

    ## Go to this fragment, as a new entry in the history: the back button
    ## comes back here.
    push : Str -> Cmd(msg)
    push = |fragment| Cmd.page(6, fragment)

    ## Go to this fragment in place of the current entry of the history.
    replace : Str -> Cmd(msg)
    replace = |fragment| Cmd.page(7, fragment)

    ## The back button: the previous entry of the history. (A function here,
    ## so that it can be a `Cmd` of any message: punk writes `Nav.back`.)
    back : () -> Cmd(msg)
    back = || Cmd.page(8, "")
}
