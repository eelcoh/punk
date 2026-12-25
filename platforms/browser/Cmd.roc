## What the app asks the browser to do after an update, as Elm's `Cmd`.
##
##     Cmd.none
##     Cmd.batch [ Cmd.focus "search", Cmd.none ]
##
## (In this file the arguments are in Roc's order: punk passes the command a
## function works on last, so `Cmd.map Page cmd` is `map(cmd, Page)` here.)
##
## Work that answers with a message, such as `Http.get`, comes from its own
## module and is a `Cmd` like these.
Cmd(msg) := [None, Focus(Str), Blur, Batch(List(Cmd(msg))), Fetch(Cmd.Request(msg))].{

    ## An HTTP request as `Http` makes it: `timeout` 0 is the default (30 s),
    ## and `on_reply` turns the shim's answer into a message.
    Request(msg) : {
        body : Str,
        headers : List((Str, Str)),
        method : Str,
        mime : Str,
        on_reply : (U8, U64, Str -> msg),
        timeout : U64,
        url : Str,
    }

    ## An HTTP request (for `Http`).
    fetch : Cmd.Request(msg) -> Cmd(msg)
    fetch = |request| Fetch(request)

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
        Fetch(r) => Fetch({ body: r.body, headers: r.headers, method: r.method, mime: r.mime, timeout: r.timeout, url: r.url, on_reply: |outcome, status, body| f((r.on_reply)(outcome, status, body)) })
    }

    ## What the shim is told to do, in order: `kind` 3 focuses the element
    ## `arg`, 4 takes the focus away (the terminal's numbers); 5 is an HTTP
    ## request, which `main.roc` gives an id and writes out.
    Host : { arg : Str, kind : U8 }

    ## The commands in order: those the shim only runs, and the requests
    ## whose answer comes back.
    Out(msg) : [Run(Cmd.Host), Request(Cmd.Request(msg))]

    to_host : Cmd(msg) -> List(Cmd.Out(msg))
    to_host = |cmd| collect(cmd, [])

    collect : Cmd(msg), List(Cmd.Out(msg)) -> List(Cmd.Out(msg))
    collect = |cmd, acc| match cmd {
        None => acc
        Focus(id) => List.append(acc, Run({ arg: id, kind: 3 }))
        Blur => List.append(acc, Run({ arg: "", kind: 4 }))
        Batch(cmds) => List.fold(cmds, acc, |a, c| collect(c, a))
        Fetch(r) => List.append(acc, Request(r))
    }
}
