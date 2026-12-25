## Data that comes from somewhere else, as the remotedata package for Elm
## (krisajenkins/remotedata, ADR 0030): one value for each state of a
## request.
##
##     type alias Model = { matches : WebData (List Match) }
##
##     view model =
##         case model.matches of
##             NotAsked -> Element.none
##             Loading -> Element.text "Loading…"
##             Failure err -> Element.text (Http.errorText err)
##             Success matches -> matchList matches
##
## A `RemoteData e a` is one of `NotAsked`, `Loading`, `Failure e` or
## `Success a`.
##
## `NotAsked` and `Loading` are the app's own: it sets them before it sends a
## request and while it waits. An `Http` request answers with `Failure` or
## `Success`.
##
## (In this file the arguments are in Roc's order: punk passes the value a
## function works on last, so `RemoteData.map f data` is `map(data, f)`.)
RemoteData(e, a) := [NotAsked, Loading, Failure(e), Success(a)].{

    ## The state of an `Http` request, which fails with an `Http.Error`.
    ## (The error is written out here: `Http` uses this module.)
    WebData(a) : RemoteData([BadUrl(Str), NotAllowed(Str), Timeout, NetworkError, BadStatus(I64, Str), BadBody(Str)], a)

    ## The value, changed; the other states as they are.
    map : RemoteData(e, a), (a -> b) -> RemoteData(e, b)
    map = |data, f| match data {
        Success(a) => Success(f(a))
        Failure(e) => Failure(e)
        Loading => Loading
        NotAsked => NotAsked
    }

    ## The error, changed.
    map_error : RemoteData(e, a), (e -> f) -> RemoteData(f, a)
    map_error = |data, f| match data {
        Failure(e) => Failure(f(e))
        Success(a) => Success(a)
        Loading => Loading
        NotAsked => NotAsked
    }

    ## Both, changed: `RemoteData.mapBoth onSuccess onError data`.
    map_both : RemoteData(e, a), (e -> f), (a -> b) -> RemoteData(f, b)
    map_both = |data, on_error, on_value| match data {
        Success(a) => Success(on_value(a))
        Failure(e) => Failure(on_error(e))
        Loading => Loading
        NotAsked => NotAsked
    }

    ## The next request, once this one succeeded.
    and_then : RemoteData(e, a), (a -> RemoteData(e, b)) -> RemoteData(e, b)
    and_then = |data, f| match data {
        Success(a) => f(a)
        Failure(e) => Failure(e)
        Loading => Loading
        NotAsked => NotAsked
    }

    ## A function in a `RemoteData` applied to a value in one: for records
    ## built from several requests (`succeed Model |> andMap a |> andMap b`).
    and_map : RemoteData(e, (a -> b)), RemoteData(e, a) -> RemoteData(e, b)
    and_map = |fns, values| match (fns, values) {
        (Success(f), Success(a)) => Success(f(a))
        (Failure(e), _) => Failure(e)
        (_, Failure(e)) => Failure(e)
        (NotAsked, _) => NotAsked
        (_, NotAsked) => NotAsked
        _ => Loading
    }

    ## Both values, once both succeeded.
    append : RemoteData(e, b), RemoteData(e, a) -> RemoteData(e, (a, b))
    append = |second, first| match (first, second) {
        (Success(a), Success(b)) => Success((a, b))
        (Failure(e), _) => Failure(e)
        (_, Failure(e)) => Failure(e)
        (NotAsked, _) => NotAsked
        (_, NotAsked) => NotAsked
        _ => Loading
    }

    ## A value that is already here.
    succeed : a -> RemoteData(e, a)
    succeed = |a| Success(a)

    ## The value, or `default` in every other state.
    with_default : RemoteData(e, a), a -> a
    with_default = |data, default| match data {
        Success(a) => a
        _ => default
    }

    ## `Just` the value, `Nothing` in every other state.
    to_maybe : RemoteData(e, a) -> [Just(a), Nothing]
    to_maybe = |data| match data {
        Success(a) => Just(a)
        _ => Nothing
    }

    ## From a `Result`: `Ok` is `Success`, `Err` is `Failure`.
    from_result : [Ok(a), Err(e)] -> RemoteData(e, a)
    from_result = |result| match result {
        Ok(a) => Success(a)
        Err(e) => Failure(e)
    }

    ## From a `Maybe`: `Nothing` is a `Failure` with this error.
    from_maybe : [Just(a), Nothing], e -> RemoteData(e, a)
    from_maybe = |maybe, error| match maybe {
        Just(a) => Success(a)
        Nothing => Failure(error)
    }

    ## `default` for every state but `Success`, which goes through `f`:
    ## `RemoteData.unwrap default f data`.
    unwrap : RemoteData(e, a), (a -> b), b -> b
    unwrap = |data, f, default| match data {
        Success(a) => f(a)
        _ => default
    }

    is_success : RemoteData(e, a) -> Bool
    is_success = |data| match data {
        Success(_) => Bool.True
        _ => Bool.False
    }

    is_failure : RemoteData(e, a) -> Bool
    is_failure = |data| match data {
        Failure(_) => Bool.True
        _ => Bool.False
    }

    is_loading : RemoteData(e, a) -> Bool
    is_loading = |data| match data {
        Loading => Bool.True
        _ => Bool.False
    }

    is_not_asked : RemoteData(e, a) -> Bool
    is_not_asked = |data| match data {
        NotAsked => Bool.True
        _ => Bool.False
    }
}
