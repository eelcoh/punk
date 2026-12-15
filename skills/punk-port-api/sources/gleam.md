# Porting from Gleam to punk

Covers `wisp` + `mist` + `pog`/`pgo` JSON APIs on PostgreSQL.

## Idiom mapping

| In Gleam (`wisp`) | In punk |
|---|---|
| `case wisp.path_segments(req) { ["notes", id] -> ... }` | `type Route` tag + `case (Http.method req, Http.segments req)` in `toRoute` |
| Middleware with `use user <- require_user(req)` | `Need.custom` + `Http.with!` / `Http.with2!` / `Http.with3!` |
| `use body <- wisp.require_json(req)` + `decode.*` | `Need.body (D.parse decoder)` (`Json.Decode` in Elm style) |
| `wisp.json_response(json.to_string_tree(...), 200)` | `Http.json 200 (E.encode 0 val)` or `Http.noContent` |
| `use x <- result.try(...)` | `x = try ...` + `Http.recover!` (`PgErr`, `RowErr`) -> `Http.problem` |
| `pog` SQL + `decode` row decoder | `table` with RLS (`Db.run!`, `Db.runAs!`) or `Sql.query` + `Row.Decoder` |
| `dotenv` / `envoy` | `Config.Decoder Settings` (`Config.secret`, `Config.signingKey`) + `SETTINGS` in `lib.rs` |
| `gleeunit` | Pure `expect` + `expect!` with `Sim.request!`, `Sim.signedToken!`, `Sim.migrate!` |

## HS256 JWT auth & settings

Add `Json` and `Tokens` (`https://github.com/eelcoh/punk-jwt/releases/download/v0.1.0/Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT.tar.zst`)
under `[packages]` in `punk.toml`, export env names in `SETTINGS` in `.punk/host/src/lib.rs`,
and wire `Config.signingKey` + `Secret.verifyHmacSha256!` + `Tokens.Jwt` inside `Need.custom`.

## Usual traps

- **Syntax differences:** Gleam's `{ }` blocks, `let x = ...`, `fn(x) { ... }`,
  `use <-`, `#(a, b)`, and `<>` become 4-space indentation, bare `x = ...`,
  `fn x = ...`, `try` / `Http.with!`, `(a, b)`, and `++` or `"${a}${b}"`.
- **Purity & effects (`!`):** Only `!` functions (`Http.with!`, `Db.run!`,
  `Time.now!`) perform effects and have `=>` in their type (`a => b`); pure functions use `->`.
- **Option & Bool names:** Gleam `Some`/`None`, `True`/`False`, `String`, `Nil`
  are punk `Just`/`Nothing`, `True`/`False`, `Str`, `{}` / `()`.
- **`BitArray` & bytes:** Request/response bodies are `List U8` (`Str.toUtf8` / `Str.fromUtf8`).
- **Pipeline argument order:** Just like Elm, punk functions take the data
  argument *last* (`List.map f list`, `List.filter pred list`), so `list |> List.map f` works directly.
- **`wisp.require_form` / actors:** OTP actors, Erlang processes, and file uploads
  aren't part of `server` — check the `SKILL.md` gap list.
