platform ""
    requires {
        [Model : model, Msg : msg] for main : {
            init : (model, Cmd(msg)),
            update : msg, model -> (model, Cmd(msg)),
            view : model -> Element(msg),
            subscriptions : model -> Sub(msg),
        }
    }
    exposes [Tui, Cmd, Sub, File, Clock, Command, Element, Font, Background, Border, Events, Input, Region, Time]
    packages {}
    provides {
        "roc_tui_init": init_for_host,
        "roc_tui_update": update_for_host,
        "roc_tui_reply": reply_for_host,
        "roc_tui_tick": tick_for_host,
        "roc_tui_event": event_for_host,
    }
    hosted {}
    targets: {
        inputs_dir: "targets/",
        x64glibc: { inputs: [app], output: Archive },
        arm64glibc: { inputs: [app], output: Archive },
        x64musl: { inputs: [app], output: Archive },
        arm64musl: { inputs: [app], output: Archive },
        x64mac: { inputs: [app], output: Archive },
        arm64mac: { inputs: [app], output: Archive },
    }

import Tui
import Cmd
import Sub
import File
import Clock
import Command
import Element
import Font
import Background
import Border
import Events
import Input
import Region
import Time

## The app as the host holds it: its model, the messages still to come
## for work the host is doing, under the ids the host was given, and the
## handlers of the frame on the screen (ADR 0027): the host names them by
## their index in that frame.
State : {
    frame : U64,
    handlers : List(Element.Handler(Msg)),
    model : Model,
    next : U64,
    waiting : List(Cmd.Waiting(Msg)),
}

## What the host gets back after each step: what to do (see `Cmd.to_host`), the new state, the timers to run (see `Sub.to_host`),
## the screen as a frame (see `Element.frame`), and whether a key was used
## (see `update_for_host`).
Step : {
    attrs : List({ a : I64, b : I64, tag : U8, text : Str }),
    cmds : List(Cmd.Host),
    frame : U64,
    nodes : List({ attrs : U64, kind : U8, size : U64, text : Str }),
    state : Box(State),
    subs : Str,
    used : Bool,
    version : U64,
}

init_for_host : {} -> Step
init_for_host = |{}| {
    (model, cmd) = main.init
    sent = Cmd.to_host(cmd, [], 0)
    drain({ frame: 0, handlers: [], model, next: sent.next, waiting: sent.waiting }, sent.now, sent.host)
}

## A key, a paste or a resize (see `Tui.event_from_host`). A key goes first
## to the `Events.onKey` handlers in `keys` (the focused element's and its
## ancestors', nearest first, in the frame `frame`), then, when none uses
## it, to what the app's `subscriptions` listen to; but when `focus_takes`
## (Tab with something to focus), it goes back unused, for the host to move
## the focus.
update_for_host : Box(State), U8, Str, U32, U8, U16, U16, U64, List(U64), Bool -> Step
update_for_host = |boxed, kind, text, code, mods, width, height, frame, keys, focus_takes| {
    state = Box.unbox(boxed)
    subs = (main.subscriptions)(state.model)
    match kind {
        1 => update_all(state, Sub.paste_msgs(subs, text))
        2 => update_all(state, Sub.resize_msgs(subs, width.to_i64(), height.to_i64()))
        _ => {
            key = Tui.key_from_host(text, code, mods)
            handled = if frame == state.frame List.fold_until(keys, Nothing, |_, index| match List.get(state.handlers, index) {
                Ok(Key(f)) => match f(key) {
                    Just(msg) => Break(Just(msg))
                    Nothing => Continue(Nothing)
                }
                _ => Continue(Nothing)
            }) else Nothing
            match handled {
                Just(msg) => update_all(state, [msg])
                Nothing => if focus_takes { ..step(state, []), used: False } else update_all(state, Sub.key_msgs(subs, key))
            }
        }
    }
}

## An event on the screen: the handler `handler` of frame `frame`, with the
## new text of an input or the new state of a checkbox. An event of an
## older frame, or a handler that isn't there, changes nothing.
event_for_host : Box(State), U64, U64, Str, Bool -> Step
event_for_host = |boxed, frame, handler, text, checked| {
    state = Box.unbox(boxed)
    msgs = if frame != state.frame [] else match List.get(state.handlers, handler) {
        Ok(Msg(msg)) => [msg]
        Ok(Change(f)) => [f(text)]
        Ok(Toggle(f)) => [f(checked)]
        _ => []
    }
    update_all(state, msgs)
}
## The timer of `ms` milliseconds went off at `now` (milliseconds since 1970).
tick_for_host : Box(State), I64, I64 -> Step
tick_for_host = |boxed, ms, now| {
    state = Box.unbox(boxed)
    update_all(state, Sub.tick_msgs((main.subscriptions)(state.model), ms, now))
}

## An answer of the host to the work it was given under `id`: in `phase`
## (`Cmd.phase_progress`, `phase_done` or `phase_failed`) with its text. An
## answer nobody waits for (to work that was cancelled or superseded)
## changes nothing.
reply_for_host : Box(State), U64, U8, Str -> Step
reply_for_host = |boxed, id, phase, text| {
    state = Box.unbox(boxed)
    match List.find_first(state.waiting, |w| w.id == id) {
        Ok(w) => {
            # Progress keeps the work waiting; anything else ends it.
            waiting = if phase == Cmd.phase_progress state.waiting else List.drop_if(state.waiting, |other| other.id == id)
            match (w.reply)(if phase > Cmd.phase_failed Cmd.phase_failed else phase, text) {
                Msg(msg) => update_all({ ..state, waiting }, [msg])
                Skip => update_all({ ..state, waiting }, [])
            }
        }
        Err(_) => step(state, [])
    }
}

## The app's update for each of these messages in turn, and for the
## messages its commands give at once (a cancelled job's `Done`); all their
## work goes to the host.
update_all : State, List(Msg) -> Step
update_all = |state, msgs| drain(state, msgs, [])

drain : State, List(Msg), List(Cmd.Host) -> Step
drain = |state, msgs, host| match List.first(msgs) {
    Ok(msg) => {
        (model, cmd) = (main.update)(msg, state.model)
        sent = Cmd.to_host(cmd, state.waiting, state.next)
        drain(
            { ..state, model, waiting: sent.waiting, next: sent.next },
            List.concat(List.drop_first(msgs, 1), sent.now),
            List.concat(host, sent.host),
        )
    }
    Err(_) => step(state, host)
}

step : State, List(Cmd.Host) -> Step
step = |state, host| {
    frame = state.frame + 1
    shown = Element.frame((main.view)(state.model))
    {
        attrs: shown.attrs,
        cmds: host,
        frame,
        nodes: shown.nodes,
        state: Box.box({ ..state, frame, handlers: shown.handlers }),
        subs: Sub.to_host((main.subscriptions)(state.model)),
        used: True,
        version: shown.version,
    }
}
