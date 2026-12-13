# ADR 0025: Request Needs, Wrapper Middleware and One Error Boundary for JSON APIs

- **Status**: Accepted (2026-12-12)
- The effectful HTTP helper names gained their `!` suffix during implementation ([#221](https://github.com/eelcoh/punk/issues/221)).
- **Context**: Research issue [#57](https://github.com/eelcoh/punk/issues/57) (Elm-style request lifecycle for the JSON API), robust JSON API priority [#19](https://github.com/eelcoh/punk/issues/19), typed routing ([#26](https://github.com/eelcoh/punk/issues/26), PR #32), JWT tutorial chapter (PR #73)
- **Related**: [ADR 0009](0009-request-isolation.md) (request boundary), [ADR 0021](0021-keep-roc-as-backend.md) (Roc stays the engine: fixed-arity functions), [ADR 0024](0024-query-ir-rendered-by-platform.md) (queries as data), [#215](https://github.com/eelcoh/punk/issues/215) (curried function values)

## Context

A server app has one entry point, `handle! : Settings -> Request => Response`.
Typed routing (`type Route`, `toRoute`) works well and stays. What is left to
the app is everything between the route and the response, and every app
writes it again. In `examples/tutorial/notes-users` and `examples/notes`:

- `json`, `problemJson`, `text`, `decodeBody` and `bearer` are defined in the
  app.
- Every `handle!` maps `PgErr`/`RowErr` to 503/500 itself, with logging.
- Authentication is a hand-written `case user! config req of` in each route
  that needs it. Forgetting it is not a compile error.
- The body is decoded inside the handler, so a handler takes a raw
  `List U8` and has to be tested through a built request.

#57 asked whether an Elm Architecture style lifecycle would help: decode the
request into a message, a pure `update` returning a response or a described
effect with a continuation, and the host running the effects.

Things considered while exploring (2026-12-11, with Eelco):

- **Elm needs `Cmd` because Elm has no effectful functions.** punk, through
  Roc, has `=>`: effects already show in the type. A `Cmd`/`Step` layer on top
  adds two things only: testing handlers without a database by feeding
  outcomes, and letting the platform see effects before they run (parallel
  independent queries, deadlines, retry safety). It costs a `Msg` per
  endpoint and, in a per-request TEA, a catch-all branch for impossible
  `(msg, model)` pairs, which is a runtime error by design.
- **Other ecosystems.** Clojure's Ring (request and response as data,
  middleware as a function around a handler) and Pedestal (interceptors as
  data, which is what lets it go async); Reitit (routes as data); Axum
  (typed extractors: a handler receives `User` and `Json<NewNote>`, never the
  raw request); Servant (the API as one type, which needs type-level
  programming that Elm, and punk, deliberately do not have); Elm's own
  `elm/json` and `elm/url` (decoders and parsers as plain values combined
  with `map2`..`mapN`); RemoteData (every outcome a tag so `case` covers them
  all).
- **Fixed arity.** Partial application works in punk, but a multi-argument
  function cannot be passed as a curried value (ADR 0021), so there is no
  `andMap`. `map2`..`mapN` is the Elm shape anyway (`elm/json` has no
  `andMap`). #215 researches curried values in the translator.

## Options considered

### A. Keep `handle!` as is, add helpers only

Put `json`, `problem` and friends in the platform. Small, but authentication
and body decoding stay hand-written per route, so a handler can still forget
to check the user.

### B. Per-request Elm Architecture (`init`/`update`/`respond` with a request model)

Most ceremony; every endpoint gets a `Msg` type and a model; impossible
`(msg, model)` combinations need a 500 branch. Pays off for long-lived
connections (SSE, websockets), not for request/response.

### C. Typed continuation (`Http.Step`) for multi-step handlers

`Http.query q Published` with a `Msg` per result. Testable without a
database, but two styles side by side and more types for every handler with
more than one query. Only worth it once the platform does something with the
described effects.

### D. Needs, wrapper middleware and one error boundary, effects stay `=>` (proposed)

Two kinds of middleware, kept apart because they do different things, plus
one place where errors become responses. Detailed below.

## Decision

Choose D. Routing stays `type Route` + `toRoute`. Effects stay `=>`. The
server platform gains:

### Needs: what a handler requires from the request

A `Need a` describes how to get an `a` from a request, or which response to
answer with when that fails. It is a value, like a decoder.

```
Need a                                                      -- opaque

Need.custom : (Request => Result a Response) -> Need a      -- an app's own need
Need.body   : (Str -> Result a Str) -> Need a               -- UTF-8 body, parsed; else 400 problem

Http.with!  : Need a -> (a => Result Response e) -> Request => Result Response e
Http.with2! : Need a -> Need b -> (a -> b => Result Response e) -> Request => Result Response e
Http.with3! : Need a -> Need b -> Need c -> (a -> b -> c => Result Response e) -> Request => Result Response e
```

- **Needs first, handler last.** `Http.with2! (signedIn config) (Need.body (D.parse newNote)) create! req`
  reads as "with a signed-in user and a body, do `create!`", and lists the
  checks in the order they run. This differs from Elm's `map2` (function
  first) on purpose; chosen by Eelco 2026-12-11.
- **The first failing need wins**, so a 401 comes before a 400.
- **The handler sees only typed values**, never the `Request`: `create! :
  User -> NewNote => Result Response _` cannot be called without a `User`,
  and can be tested with plain values.
- **`Request` is the last argument** of `Http.with*`, so a route calls it in
  full and a pipeline can apply it partially (partial application, no
  currying needed).
- `Http.with4!` is added only when a real endpoint needs it.

### Wrapper middleware: around the whole request

Ring style, no new platform type needed:

```
withLog : (Request => Response) -> Request => Response
withLog next req =
    response =
        next req

    Log.info! "${req.path} ${U16.toStr response.status}"
    response
```

Wrappers are chained with `|>`; the first in the pipe sits closest to the
route. Logging, request ids, CORS and timing are wrappers. They live in the
app (or a package), not in the platform, until a second app needs the same
one.

### One error boundary

Handlers return `Result Response e` so `try` works. `Http.recover!` turns `e`
into a response once, for the whole app:

```
Http.recover! : (e => Response) -> (Request => Result Response e) -> Request => Response
```

Response builders in the platform: `Http.json : U16 -> Str -> Response`
(encoded JSON text, `application/json`), `Http.problem : U16 -> Str ->
Response` (`application/problem+json`, RFC 9457 `title`/`status`), and
`Http.noContent`.

### Layering: the platform does not depend on the json package

The server platform has no dependency on `packages/json` today and keeps it
that way. The platform works on text (`Need.body`, `Http.json` take and give
`Str`); the json package adds `Decode.parse : Decoder a -> Str -> Result a Str`
(the error as readable text) so an app writes `Need.body (D.parse newNote)`
and `Http.json 201 (E.encode 0 (encodeNote note))`.

### The shape of an app

```
handle! : Settings -> Request => Response
handle! config req =
    app =
        route! config
            |> Http.recover! failure!
            |> withRequestId
            |> withLog

    app req


route! : Settings -> Request => Result Response _
route! config req =
    case toRoute req of
        Just CreateNote ->
            Http.with2! (signedIn config) (Need.body (D.parse newNote)) create! req

        Just (PinNote id) ->
            Http.with! (signedIn config) (pin! id) req

        Nothing ->
            Ok (Http.problem 404 "not found")


signedIn : Settings -> Need User
signedIn config =
    Need.custom
        (fn req =
            case user! config req of
                Ok user ->
                    Ok user

                Err problem ->
                    Log.info! "refused a token: ${tokenProblem problem}"
                    Err (Http.problem 401 "this needs a valid token")
        )
```

`handle! config req = app req` instead of `handle! config = ...`: the platform
calls `handle!` with both arguments at once, and a Roc function has a fixed
arity.

### Not decided here

- **Binding the request identity once for row-level security.** Queries
  still say `Db.runAs! user`. Whether a need like `signedIn` can bind the user
  to the request's database context is a follow-up.
- **Described effects (`Task`) for multi-step handlers**, parallel
  independent queries and deadlines per effect: revisit when the platform
  can do something with them, with the notes pin route as the test case.
- **The API as data** (a list of endpoints from which routing, OpenAPI
  documentation and `punk check` rules such as "every writing route needs a
  signed-in user" follow).

## Consequences

- Apps stop redefining response helpers, error mapping and token checks;
  the tutorial chapters and `punk new` get shorter.
- A route that needs a user says so in one place, visible at a glance, and
  the handler cannot be reached without one.
- Handlers become plain functions of typed values; `expect!` tests can call
  them without building a request.
- Two kinds of middleware to learn, but each is a plain function type; no
  framework, no new syntax, no host interface change (the host still calls
  `handle!`).
- `Http.with!`..`with3!` is arity-bound like `map2`..`mapN`; #215 may later
  allow an `andMap`-style form.
- The examples (`examples/notes`, `examples/tutorial/notes-users`), the
  `punk new` server template, `llms.txt` and `platforms/server/README.md`
  move to this style.
