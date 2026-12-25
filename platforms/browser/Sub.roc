import Browser

## What the app listens to, as Elm's `Sub`: the platform asks the app's
## `subscriptions` after every update and passes on what it listens to now.
##
##     subscriptions : Model -> Sub Msg
##     subscriptions model =
##         Sub.batch
##             [ Sub.onKey Pressed
##             , if model.running then Clock.every 1000 Tick else Sub.none
##             ]
##
## (In this file the arguments are in Roc's order, as in `Cmd.roc`.)
Sub(msg) := [None, Batch(List(Sub(msg))), OnKey(Browser.Key -> msg), Every(I64, (I64 -> msg)), OnFragment(Str -> msg)].{

    ## Nothing. (A function here, so that it can be a `Sub` of any message:
    ## punk writes `Sub.none`.)
    none : () -> Sub(msg)
    none = || None

    ## All of these.
    batch : List(Sub(msg)) -> Sub(msg)
    batch = |subs| Batch(subs)

    ## Every key the page doesn't use itself: not one typed into a text
    ## input, and not one an element's `Events.onKey` uses.
    on_key : (Browser.Key -> msg) -> Sub(msg)
    on_key = |to_msg| OnKey(to_msg)

    ## The same, its messages wrapped: for a part of the app with its own
    ## messages, as Elm's `Sub.map`.
    map : Sub(a), (a -> b) -> Sub(b)
    map = |sub, f| match sub {
        None => None
        Batch(subs) => Batch(List.map(subs, |s| map(s, f)))
        OnKey(g) => OnKey(|key| f(g(key)))
        Every(ms, g) => Every(ms, |now| f(g(now)))
        OnFragment(g) => OnFragment(|fragment| f(g(fragment)))
    }

    ## The page's fragment, for `Nav.onFragment`.
    on_fragment : (Str -> msg) -> Sub(msg)
    on_fragment = |to_msg| OnFragment(to_msg)

    ## Whether it listens to the fragment.
    listens_to_fragment : Sub(msg) -> Bool
    listens_to_fragment = |sub| match sub {
        OnFragment(_) => True
        Batch(subs) => List.any(subs, listens_to_fragment)
        _ => False
    }

    ## The messages for the fragment.
    fragment_msgs : Sub(msg), Str -> List(msg)
    fragment_msgs = |sub, fragment| match sub {
        OnFragment(f) => [f(fragment)]
        Batch(subs) => List.join(List.map(subs, |s| fragment_msgs(s, fragment)))
        _ => []
    }

    ## A message every `ms` milliseconds, with the time then, for
    ## `Clock.every`.
    every : I64, (I64 -> msg) -> Sub(msg)
    every = |ms, to_msg| Every(if ms < 1 1 else ms, to_msg)

    ## Whether it listens to keys.
    listens_to_keys : Sub(msg) -> Bool
    listens_to_keys = |sub| match sub {
        OnKey(_) => True
        Batch(subs) => List.any(subs, listens_to_keys)
        _ => False
    }

    ## The messages for a key.
    key_msgs : Sub(msg), Browser.Key -> List(msg)
    key_msgs = |sub, key| match sub {
        OnKey(f) => [f(key)]
        Batch(subs) => List.join(List.map(subs, |s| key_msgs(s, key)))
        _ => []
    }

    ## The messages for the timer of `ms` milliseconds, at `now`.
    tick_msgs : Sub(msg), I64, I64 -> List(msg)
    tick_msgs = |sub, ms, now| match sub {
        Every(every_ms, f) => if every_ms == ms [f(now)] else []
        Batch(subs) => List.join(List.map(subs, |s| tick_msgs(s, ms, now)))
        _ => []
    }

    ## The intervals of its timers, each once.
    intervals : Sub(msg), List(I64) -> List(I64)
    intervals = |sub, acc| match sub {
        Every(ms, _) => if List.contains(acc, ms) acc else List.append(acc, ms)
        Batch(subs) => List.fold(subs, acc, |a, s| intervals(s, a))
        _ => acc
    }
}
