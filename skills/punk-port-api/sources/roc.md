# Porting from Roc to punk

Covers `basic-webserver` and standard Roc packages. Punk compiles via Roc, but
its syntax, standard library, and server capabilities follow Elm rather than raw Roc.

## Idiom mapping

| In Roc (`basic-webserver`) | In punk |
|---|---|
| `app [Model, server] { pf: platform ... }` | `module Main exposing (Settings, main)` + `punk.toml` (`platform = "server"`) |
| `Model` init via `Task` + `Effect` | `settings : Config.Decoder Settings` + `SETTINGS` in `.punk/host/src/lib.rs` |
| `respond! : Request, Model => Result Response _` | `handle! : Settings -> Request => Response` (`Http.recover!`) |
| Manual `Str.split_on(url, "/")` match | `type Route` + `case (Http.method req, Http.segments req)` in `toRoute` |
| Custom request auth check in handler | `Need.custom` + `Http.with!` / `Http.with2!` / `Http.with3!` |
| `json.Json.utf8` / abilities (`Decode`, `Encode`) | Elm-style `Json.Decode` (`Need.body (D.parse d)`) & `Json.Encode` |
| `Result.map_err!` / explicit error matching | `try` + `Http.recover!` (`PgErr`, `RowErr`) -> `Http.problem` |
| `pg` / `sqlite3` SQL commands | Built-in `table` + RLS (`Db.run!`, `Db.runAs!`) or `Sql.query` + `Row` / `Mongo` |
| `expect` | Pure `expect` + effectful `expect!` & `simulations` (`Sim.*`) |

## HS256 JWT auth & settings

Add `Json` and `Tokens` (`https://github.com/eelcoh/punk-jwt/releases/download/v0.2.1/Fo8bFepkT2BEKwgmU6GNALxwdbRWZcJVD9zuP8JUxTE6.tar.zst`)
under `[packages]` in `punk.toml`, export env names in `SETTINGS` in `.punk/host/src/lib.rs`,
and wire `Config.signingKey` + `Secret.verifyHmacSha256!` + `Tokens.Jwt` inside `Need.custom`.

## Usual traps

- **Syntax (`P001`):** Write `f a b` (not `f(a, b)`), `fn x = ...` (not `|x| { ... }`),
  `case x of` with `->` (not `match x { ... => ... }`), `try expr` (not `expr?`),
  `Result ok err` (not `Try(ok, err)`), and 4-space indentation without braces.
- **No `.roc` files in apps (`P103`):** You cannot write or import a `.roc` helper
  module in a punk app. Convert helpers to `.punk` or use `[packages]` in `punk.toml`.
- **Function types (`->` vs `=>`):** Write `A -> B => C` (not `A, B => C`), and
  annotate every exposed top-level function (`P201`).
- **Stdlib names (`roc/name-not-in-scope`):** Use `List.filter` (not `keep_if`),
  `String.startsWith` / `Str.splitFirst` (not `Str.starts_with`), `Just`/`Nothing`
  (with `Maybe`), and `E.object` / `E.encode 0` (`Json` package).
- **Lookups give a `Maybe` (`P604`):** `List.get`, `List.first`, `List.findFirst`, `Dict.get`
  and `U64.fromStr` return `Just`/`Nothing` (not `Ok`/`Err`). Before `try`, name the error:
  `try (Dict.get id users |> Result.fromMaybe UnknownUser)`. There is no `??`: use
  `Maybe.withDefault`.
- **Capabilities (`P501`) & loops:** No `crash` (`P101`) or `dbg` (`P102`) in app
  code, no `while`/`for` loops, and declare `clock`, `random`, `log`, `postgres`,
  `http`, etc. explicitly in `punk.toml`.
- **`List.concat` argument order:** Like Elm, `List.concat` takes `(first, second)`
  only if non-piped — in pipelines `b |> List.concat a` yields `a ++ b`! Prefer explicit lists or `fold`.
