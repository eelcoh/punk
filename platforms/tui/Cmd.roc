## What the app asks the platform to do after an update, as Elm's `Cmd`: a
## value that describes work, which the platform does and answers with a
## message. The app never waits: the answer comes later as `Msg msg`.
##
##     Cmd.none
##     Cmd.quit
##     Cmd.batch [ Cmd.after 500 Tick, File.read "library.json" Loaded ]
##
## (In this file the arguments are in Roc's order: punk passes the command a
## function works on last, so `Cmd.map Page cmd` is `map(cmd, Page)` here.)
##
## Work is done off the screen's thread. A piece of work is a host command
## (ADR 0028): `name` says which (the platform's own start with `:`, such as
## `:read`; the app's are the names of its `punk.toml`), `arg` is what it
## works on, `key` names a job the app can cancel or supersede (empty for
## other work), and `reply` turns each answer into the app's message, or
## into nothing (a progress message that doesn't decode).
Cmd(msg) := [None, Quit, Focus(Str), Blur, Batch(List(Cmd(msg))), Work({ name : Str, arg : Str, key : Str, reply : U8, Str -> [Msg(msg), Skip] }), Cancel(Str)].{

    ## Nothing to do. (A function here, so that it can be a `Cmd` of any
    ## message: punk writes `Cmd.none`.)
    none : () -> Cmd(msg)
    none = || None

    ## End the program. The platform restores the terminal; running jobs are
    ## told to stop, and not waited for.
    quit : () -> Cmd(msg)
    quit = || Quit

    ## Give focus to the element with this `Element.id`, as Elm's
    ## `Browser.Dom.focus`. Nothing happens when there is no such element, or
    ## it can't get focus.
    focus : Str -> Cmd(msg)
    focus = |id| Focus(id)

    ## Scroll to the top: nothing in the terminal for now (the browser
    ## scrolls its page, ADR 0030).
    scroll_to_top : () -> Cmd(msg)
    scroll_to_top = || None

    ## Scroll the element with this id into view: nothing in the terminal
    ## for now.
    scroll_to : Str -> Cmd(msg)
    scroll_to = |_| None

    ## Take focus away: no element has it.
    blur : () -> Cmd(msg)
    blur = || Blur

    ## All of these, in this order.
    batch : List(Cmd(msg)) -> Cmd(msg)
    batch = |cmds| Batch(cmds)

    ## The message, this many milliseconds from now, on the platform's clock.
    after : msg, I64 -> Cmd(msg)
    after = |msg, ms| Work({ name: ":after", arg: if ms < 0 "0" else ms.to_str(), key: "", reply: |phase, _| if phase == phase_progress Skip else Msg(msg) })

    ## The same work, its message wrapped: for a part of the app with its
    ## own messages, as Elm's `Cmd.map`.
    map : Cmd(a), (a -> b) -> Cmd(b)
    map = |cmd, f| match cmd {
        None => None
        Quit => Quit
        Focus(id) => Focus(id)
        Blur => Blur
        Batch(cmds) => Batch(List.map(cmds, |c| map(c, f)))
        Work(w) => Work({ name: w.name, arg: w.arg, key: w.key, reply: |phase, text| match (w.reply)(phase, text) {
            Msg(m) => Msg(f(m))
            Skip => Skip
        } })
        Cancel(key) => Cancel(key)
    }

    ## A host command, for the platform's own modules (`File`, `Clock`,
    ## `Command`): `reply` gets the phase of each answer (see below) and its
    ## text.
    work : Str, Str, Str, (U8, Str -> [Msg(msg), Skip]) -> Cmd(msg)
    work = |name, arg, key, reply| Work({ name, arg, key, reply })

    ## The zone the program gives the app, as text (for `Time.here`).
    zone : (Str -> msg) -> Cmd(msg)
    zone = |to_msg| Work({ name: ":zone", arg: "", key: "", reply: |phase, text| if phase == 0 Skip else Msg(to_msg(text)) })

    ## Stop the job with this key (see `Command.cancel`).
    cancel : Str -> Cmd(msg)
    cancel = |key| Cancel(key)

    ## The phases of an answer: a progress message, the result, the reason
    ## the work failed, and (made by the platform, never sent by the host)
    ## cancelled.
    phase_progress : U8
    phase_progress = 0

    phase_done : U8
    phase_done = 1

    phase_failed : U8
    phase_failed = 2

    phase_cancelled : U8
    phase_cancelled = 3

    ## What the host is told to do, one record each: `kind` 0 runs the
    ## command `name` with `arg` under the id `id` (a job when `key` isn't
    ## empty), 1 stops the run `id`, 2 quits, 3 focuses the element `arg`,
    ## 4 takes the focus away.
    Host : { arg : Str, id : U64, key : Str, kind : U8, name : Str }

    ## A piece of work the app waits for the answers to.
    Waiting(msg) : { id : U64, key : Str, reply : U8, Str -> [Msg(msg), Skip] }

    ## The command as the host reads it, with the work still waiting for
    ## answers (`waiting`, ids from `next` on) and the messages the app gets
    ## at once (a job's `Done (Err Cancelled)`). Starting a job under a key
    ## that runs already stops the old run: its answers are never awaited
    ## again.
    to_host : Cmd(msg), List(Cmd.Waiting(msg)), U64 -> { host : List(Cmd.Host), waiting : List(Cmd.Waiting(msg)), next : U64, now : List(msg) }
    to_host = |cmd, waiting, next| collect(cmd, { host: [], waiting, next, now: [] })

    collect : Cmd(msg), { host : List(Cmd.Host), waiting : List(Cmd.Waiting(msg)), next : U64, now : List(msg) } -> { host : List(Cmd.Host), waiting : List(Cmd.Waiting(msg)), next : U64, now : List(msg) }
    collect = |cmd, acc| match cmd {
        None => acc
        Quit => { ..acc, host: List.append(acc.host, { arg: "", id: 0, key: "", kind: 2, name: "" }) }
        Focus(id) => { ..acc, host: List.append(acc.host, { arg: id, id: 0, key: "", kind: 3, name: "" }) }
        Blur => { ..acc, host: List.append(acc.host, { arg: "", id: 0, key: "", kind: 4, name: "" }) }
        Batch(cmds) => List.fold(cmds, acc, |a, c| collect(c, a))
        Work(w) => {
            stopped = if w.key == "" acc else stop(acc, w.key)
            {
                ..stopped,
                host: List.append(stopped.host, { arg: w.arg, id: stopped.next, key: w.key, kind: 0, name: w.name }),
                waiting: List.append(stopped.waiting, { id: stopped.next, key: w.key, reply: w.reply }),
                next: stopped.next + 1,
            }
        }
        Cancel(key) => {
            cancelled = List.keep_if(acc.waiting, |w| key != "" and w.key == key)
            stopped = stop(acc, key)
            now = List.fold(cancelled, stopped.now, |msgs, w| match (w.reply)(phase_cancelled, "") {
                Msg(m) => List.append(msgs, m)
                Skip => msgs
            })
            { ..stopped, now }
        }
    }

    ## The host stops the runs of the job `key`, and their answers are no
    ## longer awaited.
    stop : { host : List(Cmd.Host), waiting : List(Cmd.Waiting(msg)), next : U64, now : List(msg) }, Str -> { host : List(Cmd.Host), waiting : List(Cmd.Waiting(msg)), next : U64, now : List(msg) }
    stop = |acc, key| {
        runs = List.keep_if(acc.waiting, |w| key != "" and w.key == key)
        {
            ..acc,
            host: List.concat(acc.host, List.map(runs, |w| { arg: "", id: w.id, key, kind: 1, name: "" })),
            waiting: List.drop_if(acc.waiting, |w| key != "" and w.key == key),
        }
    }
}
