platform ""
    requires {
        [Model : model, Msg : msg] for main : {
            init : (model, Cmd(msg)),
            update : msg, model -> (model, Cmd(msg)),
            view : model -> Element(msg),
            subscriptions : model -> Sub(msg),
        }
    }
    exposes [Browser, Cmd, Sub, Clock, Element, Font, Background, Border, Events, Input]
    packages {}
    provides {
        "roc_browser_init": init_for_host,
        "roc_browser_step": step_for_host,
    }
    targets: {
        inputs_dir: "targets/",
        wasm32: {
            inputs: ["host.wasm", app],
            exports: ["punk_abi", "punk_input", "punk_init", "punk_step", "punk_output_len", "punk_release", "punk_live"],
        },
    }

import Browser
import Cmd
import Sub
import Clock
import Element
import Font
import Background
import Border
import Events
import Input

## The app as the host holds it between calls: its model, and the handlers
## of the frame on the page (ADR 0027). The page names a handler by its
## index in that frame.
State : {
    frame : U64,
    handlers : List(Element.Handler(Msg)),
    model : Model,
}

## What a call gives the host: the new state, and what the shim does with it
## as text (see `encode`).
Out : { out : Str, state : Box(State) }

## The app's first step. (The text is not used: wasm passes no empty
## records.)
init_for_host : Str -> Out
init_for_host = |_| {
    (model, cmd) = main.init
    step({ frame: 0, handlers: [], model }, [], cmd, True)
}

## Something happened on the page. `kind` says what, and `input` holds its
## numbers on a first line, space-separated, and its text after that:
##
## - 1, an event: `frame handler checked`, then the new text of an input.
##   An event of an older frame, or a handler that isn't there, changes
##   nothing.
## - 2, a key: `frame code mods focus_takes handler...`, then the key's
##   character. The key goes to the `Events.onKey` handlers listed (the
##   focused element's and its ancestors', nearest first, in `frame`), and
##   when none uses it to `Sub.onKey`; but when `focus_takes` (Tab) it goes
##   back unused, for the browser to move the focus.
## - 3, a timer: `ms now`.
step_for_host : Box(State), U8, Str -> Out
step_for_host = |boxed, kind, input| {
    state = Box.unbox(boxed)
    (head, text) = match Str.split_first(input, "\n") {
        Ok({ before, after }) => (before, after)
        Err(_) => (input, "")
    }
    numbers = List.map(Str.split_on(head, " "), |word| match U64.from_str(word) {
        Ok(n) => n
        Err(_) => 0
    })
    at = |i| match List.get(numbers, i) {
        Ok(n) => n
        Err(_) => 0
    }
    match kind {
        1 => {
            msgs = if at(0) != state.frame [] else match List.get(state.handlers, at(1)) {
                Ok(Msg(msg)) => [msg]
                Ok(Change(f)) => [f(text)]
                Ok(Toggle(f)) => [f(at(2) == 1)]
                _ => []
            }
            update_all(state, msgs)
        }
        2 => {
            key = Browser.key_from_host(text, at(1), at(2))
            handlers = List.drop_first(numbers, 4)
            handled = if at(0) == state.frame List.fold_until(handlers, Nothing, |_, index| match List.get(state.handlers, index) {
                Ok(Key(f)) => match f(key) {
                    Just(msg) => Break(Just(msg))
                    Nothing => Continue(Nothing)
                }
                _ => Continue(Nothing)
            }) else Nothing
            match handled {
                Just(msg) => update_all(state, [msg])
                Nothing => {
                    subs = (main.subscriptions)(state.model)
                    if at(3) == 1 or !Sub.listens_to_keys(subs) {
                        step(state, [], Cmd.none(), False)
                    } else {
                        update_all(state, Sub.key_msgs(subs, key))
                    }
                }
            }
        }
        3 => {
            ms = at(0).to_i64_wrap()
            now = at(1).to_i64_wrap()
            update_all(state, Sub.tick_msgs((main.subscriptions)(state.model), ms, now))
        }
        _ => step(state, [], Cmd.none(), False)
    }
}

## The app's update for each of these messages in turn; their commands go to
## the shim in order.
update_all : State, List(Msg) -> Out
update_all = |state, msgs| {
    (model, cmds) = List.fold(msgs, (state.model, []), |(m, acc), msg| {
        (next, cmd) = (main.update)(msg, m)
        (next, List.append(acc, cmd))
    })
    step({ ..state, model }, cmds, Cmd.none(), True)
}

step : State, List(Cmd(Msg)), Cmd(Msg), Bool -> Out
step = |state, cmds, cmd, used| {
    frame = state.frame + 1
    shown = Element.frame((main.view)(state.model))
    subs = (main.subscriptions)(state.model)
    host = List.join(List.map(List.append(cmds, cmd), Cmd.to_host))
    {
        out: encode(frame, shown, host, subs, used),
        state: Box.box({ ..state, frame, handlers: shown.handlers }),
    }
}

## The step as the shim reads it (`read` in `shim/browser.mjs`): words separated
## by one space, and every text as its length in bytes, a colon and the
## bytes, so no text needs escaping:
##
##     punk-browser 1 frame version used nodes attrs cmds keys timers
##     kind size attrs len:text      (each node, in tree order)
##     tag a b len:text              (each attribute, in node order)
##     kind len:arg                  (each command)
##     ms                            (each timer)
##
## `used` is 1 when the step came from something the app used; `keys` is 1
## when the app listens to keys.
encode : U64, { attrs : List({ a : I64, b : I64, tag : U8, text : Str }), handlers : List(Element.Handler(msg)), nodes : List({ attrs : U64, kind : U8, size : U64, text : Str }), version : U64 }, List(Cmd.Host), Sub(Msg), Bool -> Str
encode = |frame, shown, host, subs, used| {
    timers = Sub.intervals(subs, [])
    header = [
        "punk-browser",
        "1",
        frame.to_str(),
        shown.version.to_str(),
        if used "1" else "0",
        List.len(shown.nodes).to_str(),
        List.len(shown.attrs).to_str(),
        List.len(host).to_str(),
        if Sub.listens_to_keys(subs) "1" else "0",
        List.len(timers).to_str(),
    ]
    nodes = List.map(shown.nodes, |n| "${n.kind.to_str()} ${n.size.to_str()} ${n.attrs.to_str()} ${text(n.text)}")
    attrs = List.map(shown.attrs, |a| "${a.tag.to_str()} ${a.a.to_str()} ${a.b.to_str()} ${text(a.text)}")
    cmds = List.map(host, |c| "${c.kind.to_str()} ${text(c.arg)}")
    ms = List.map(timers, |t| t.to_str())
    Str.join_with(List.join([header, nodes, attrs, cmds, ms]), " ")
}

text : Str -> Str
text = |t| "${Str.count_utf8_bytes(t).to_str()}:${t}"
