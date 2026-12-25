## What the app asks the browser to do after an update, as Elm's `Cmd`.
##
##     Cmd.none
##     Cmd.batch [ Cmd.focus "search", Cmd.none ]
##
## (In this file the arguments are in Roc's order: punk passes the command a
## function works on last, so `Cmd.map Page cmd` is `map(cmd, Page)` here.)
##
## v1 of the web platform has no work that answers with a message (no
## `Http`, no storage): those come with #363.
Cmd(msg) := [None, Focus(Str), Blur, Batch(List(Cmd(msg)))].{

    ## Nothing to do. (A function here, so that it can be a `Cmd` of any
    ## message: punk writes `Cmd.none`.)
    none : () -> Cmd(msg)
    none = || None

    ## Give focus to the element with this `Element.id`, as Elm's
    ## `Browser.Dom.focus`. Nothing happens when there is no such element, or
    ## it can't get focus.
    focus : Str -> Cmd(msg)
    focus = |id| Focus(id)

    ## Take focus away: no element has it.
    blur : () -> Cmd(msg)
    blur = || Blur

    ## All of these, in this order.
    batch : List(Cmd(msg)) -> Cmd(msg)
    batch = |cmds| Batch(cmds)

    ## The same, its messages wrapped: for a part of the app with its own
    ## messages, as Elm's `Cmd.map`.
    map : Cmd(a), (a -> b) -> Cmd(b)
    map = |cmd, f| match cmd {
        None => None
        Focus(id) => Focus(id)
        Blur => Blur
        Batch(cmds) => Batch(List.map(cmds, |c| map(c, f)))
    }

    ## What the shim is told to do, in order: `kind` 3 focuses the element
    ## `arg`, 4 takes the focus away (the terminal's numbers).
    Host : { arg : Str, kind : U8 }

    to_host : Cmd(msg) -> List(Cmd.Host)
    to_host = |cmd| collect(cmd, [])

    collect : Cmd(msg), List(Cmd.Host) -> List(Cmd.Host)
    collect = |cmd, acc| match cmd {
        None => acc
        Focus(id) => List.append(acc, { arg: id, kind: 3 })
        Blur => List.append(acc, { arg: "", kind: 4 })
        Batch(cmds) => List.fold(cmds, acc, |a, c| collect(c, a))
    }
}
