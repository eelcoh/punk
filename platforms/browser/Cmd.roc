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
Cmd(msg) := [None, Focus(Str), Blur, Batch(List(Cmd(msg))), Fetch(Cmd.Request(msg)), Page(U8, Str), Ask(U8, List(Str), (U8, U64, Str -> msg))].{

    ## An HTTP request as `Http` makes it: `timeout` 0 is the default (30 s),
    ## and `on_reply` turns the shim's answer into a message: the outcome,
    ## the status, the head (`Http.metadata`) and the body.
    Request(msg) : {
        body : Str,
        headers : List((Str, Str)),
        method : Str,
        mime : Str,
        on_reply : (U8, U64, Str, Str -> msg),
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

    ## Scroll the page to its top (ADR 0030), as for a new step of a form.
    scroll_to_top : () -> Cmd(msg)
    scroll_to_top = || Page(9, "")

    ## Scroll the element with this `Element.id` into view. Nothing happens
    ## when there is no such element.
    scroll_to : Str -> Cmd(msg)
    scroll_to = |id| Page(10, id)

    ## Something the page answers, by its kind, with its texts (for
    ## `Storage` and `Clipboard`): `on_reply` gets the outcome, a status and a text.
    ask : U8, List(Str), (U8, U64, Str -> msg) -> Cmd(msg)
    ask = |kind, texts, on_reply| Ask(kind, texts, on_reply)

    ## The page's zone, as text (for `Time.here`): the browser answers
    ## an ask of kind 14.
    zone : (Str -> msg) -> Cmd(msg)
    zone = |to_msg| Ask(14, [], |_, _, text| to_msg(text))

    ## Something else the page does, by its kind (for `Nav`).
    page : U8, Str -> Cmd(msg)
    page = |kind, arg| Page(kind, arg)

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
        Page(kind, arg) => Page(kind, arg)
        Ask(kind, texts, g) => Ask(kind, texts, |outcome, status, body| f(g(outcome, status, body)))
        Fetch(r) => Fetch({ body: r.body, headers: r.headers, method: r.method, mime: r.mime, timeout: r.timeout, url: r.url, on_reply: |outcome, status, head, body| f((r.on_reply)(outcome, status, head, body)) })
    }

    ## What the shim is told to do, in order: `kind` 3 focuses the element
    ## `arg`, 4 takes the focus away (the terminal's numbers); 5 is an HTTP
    ## request, which `main.roc` gives an id and writes out; 6 pushes the
    ## fragment `arg`, 7 replaces it, 8 goes back; 9 scrolls to the top and
    ## 10 to the element `arg`; 11 reads a stored value and 12 saves one,
    ## with an id as a request has, 13 removes one, 14 asks
    ## for the page's zone, and 15 puts a text on the clipboard.
    Host : { arg : Str, kind : U8 }

    ## The commands in order: those the shim only runs, and the requests
    ## whose answer comes back.
    Out(msg) : [Run(Cmd.Host), Request(Cmd.Request(msg)), Ask(U8, List(Str), (U8, U64, Str -> msg))]

    to_host : Cmd(msg) -> List(Cmd.Out(msg))
    to_host = |cmd| collect(cmd, [])

    collect : Cmd(msg), List(Cmd.Out(msg)) -> List(Cmd.Out(msg))
    collect = |cmd, acc| match cmd {
        None => acc
        Focus(id) => List.append(acc, Run({ arg: id, kind: 3 }))
        Blur => List.append(acc, Run({ arg: "", kind: 4 }))
        Batch(cmds) => List.fold(cmds, acc, |a, c| collect(c, a))
        Page(kind, arg) => List.append(acc, Run({ arg, kind }))
        Ask(kind, texts, on_reply) => List.append(acc, Ask(kind, texts, on_reply))
        Fetch(r) => List.append(acc, Request(r))
    }
}
