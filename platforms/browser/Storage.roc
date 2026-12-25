import Cmd

## Small things the page remembers between visits, in the browser's
## `localStorage` (ADR 0030). Needs `storage = true` under `[capabilities]`
## in `punk.toml`.
##
##     init = ( model, Storage.get "banner-count" GotCount )
##
##     update msg model =
##         case msg of
##             GotCount (Just text) -> ...
##             GotCount Nothing -> ...
##             BannerShown -> ( model, Storage.set "banner-count" (String.fromInt n) Saved )
##
## Values are text: write structure as JSON. Each app has its own keys
## (`punk:<app>:` in front, which the app doesn't see). A key is at most 256
## bytes, a value at most 64 KiB, and all of an app's keys and values at
## most 1 MiB.
##
## (In this file the arguments are in Roc's order: punk passes the value a
## function works on last, so `Storage.get key GotCount` is
## `get(GotCount, key)` here.)
Storage := [].{

    ## Why a value wasn't saved: over a limit, or the browser doesn't store
    ## anything for this page (private mode, storage turned off, full).
    Error : [TooLarge, Unavailable]

    ## The value of `key`: `Nothing` when there is none, and also when the
    ## browser doesn't store anything for the page (find that out from
    ## `set`).
    get : ([Just(Str), Nothing] -> msg), Str -> Cmd(msg)
    get = |to_msg, key| Cmd.ask(11, [key], |outcome, _, value| to_msg(if outcome == 0 Just(value) else Nothing))

    ## Save `value` as `key`. Nothing is written when it fails.
    set : (Try({}, Storage.Error) -> msg), Str, Str -> Cmd(msg)
    set = |to_msg, key, value| Cmd.ask(12, [key, value], |outcome, _, _| to_msg(
        match outcome {
            0 => Ok({})
            1 => Err(TooLarge)
            _ => Err(Unavailable)
        },
    ))

    ## Forget `key`.
    remove : Str -> Cmd(msg)
    remove = |key| Cmd.page(13, key)
}
