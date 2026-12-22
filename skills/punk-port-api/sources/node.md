# Porting from Node / TypeScript to punk

Covers Express, Fastify, `node:http`, Prisma, and `pg` APIs on PostgreSQL or Mongo.

## Idiom mapping

| In Node / TypeScript | In punk |
|---|---|
| `app.get("/notes/:id", h)` / `req.method` | `type Route` tag + `case (Http.method req, Http.segments req)` in `toRoute` |
| Express auth middleware (`req.user = ...`) | `Need.custom (fn req = ...)` passed into `Http.with!` / `Http.with2!` |
| `JSON.parse` + `typeof` body guards | `Need.body (D.parse decoder)` (invalid JSON or missing/wrong field -> 400) |
| `JSON.stringify` helper | `E.object [("id", E.string ...)]` -> `Http.json status (E.encode 0 val)` |
| Custom error JSON `{ error }` | `Http.problem status message` (RFC 9457) or `Http.noContent` (204) |
| Top-level `try { ... } catch (e)` | Return `Result Response _` with `try`; handle `PgErr` / `RowErr` in `Http.recover!` |
| `pg` `WHERE owner = $2` / Prisma client | `table` with RLS policies (`read`, `insert`, `update`, `delete`) + `Db.runAs! user` |
| Numbered `migrations/*.sql` | `punk check --schema src/Main.punk` -> `src/schema.sql` + `Owner::migrate` |
| `process.env` checks on boot | `Config.Decoder Settings` (`Config.secret`, `Config.signingKey`) + `SETTINGS` in `lib.rs` |
| `node:test` / Jest / Vitest + DB | Pure `expect` + `expect!` with `Sim.request!`, `Sim.signedToken!`, `Sim.migrate!` |

## HS256 JWT auth & settings

Add `Json` and `Tokens` in `punk.toml` under `[packages]` and list the env vars
in `.punk/host/src/lib.rs` (`pub const SETTINGS: &[&str] = &["JWT_KEY", "JWT_ISSUER", "JWT_AUDIENCE"];`):

```toml
[packages]
Json = "json"
Tokens = "https://github.com/eelcoh/punk-jwt/releases/download/v0.1.0/Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT.tar.zst"
```

```punk
import Tokens.Jwt as Jwt
import Platform.Config as Config
import Platform.Secret as Secret
import Platform.Time as Time

type alias Settings =
    { jwtKey : Secret, policy : Jwt.Policy }

settings : Config.Decoder Settings
settings =
    Config.map3
        (fn jwtKey issuer audience =
            { jwtKey, policy = { issuer, audience, tokenType = "JWT" } }
        )
        (Config.signingKey "JWT_KEY")
        (Config.text "JWT_ISSUER")
        (Config.text "JWT_AUDIENCE")
```

In `Need.custom`, extract the bearer token cleanly and verify with:
`try Jwt.prepare token` -> `Jwt.macInput unchecked` ->
`Secret.verifyHmacSha256! signingInput mac config.jwtKey` ->
`Jwt.finish config.policy (Time.posixToMillis (Time.now! ()) // 1000) verified unchecked`.

## Route dispatch & Postgres RLS sketch

```punk
route! : Settings -> Request => Result Response _
route! config req =
    case toRoute req of
        Just CreateNote ->
            Http.with2! (signedIn config) (Need.body (D.parse newNote)) create! req

        Just (RemoveNote id) ->
            Http.with! (signedIn config) (fn user = remove! user id) req

        Nothing ->
            Ok (Http.problem 404 "not found")
```

Declare `[capabilities]` (`clock = true`, `random = true`, `log = true`) and
`[capabilities.postgres] notes = ["read", "insert", "delete"]` in `punk.toml`.

## Usual traps

- **`undefined` vs `null` vs bad field type:** `D.maybe (D.field "k" D.bool)`
  turns `"k": "wrong"` into `Nothing`! To reject wrong types while allowing
  omission, decode `D.value` first or use `D.nullable` when `"k": null` is expected.
- **Mutable request context:** There is no `req.user` mutation. Pass `Need`s in
  order to `Http.with2!` / `Http.with3!` so the handler receives typed arguments.
- **`req.headers` casing & bearer parsing:** Request headers are lower-cased, and
  `Http.header "authorization" req` is case-insensitive. Always check
  `String.startsWith "Bearer "` before `Str.dropPrefix "Bearer "` (otherwise a raw token still has no prefix removed, or fail cleanly).
- **`typeof null === "object"` & plain arrays:** `D.field` fails with 400 on
  nulls, primitives, and JSON arrays automatically via `Need.body`.
- **Timestamps & `rowCount`:** `Time.toIso8601` matches JS `Date.toISOString()`
  (`YYYY-MM-DDTHH:mm:ss.sssZ`). `Db.delete` returns `Int` directly instead of `result.rowCount ?? 0`.
- **Express middleware (CORS, cookies, uploads, cron):** Check the `SKILL.md`
  gap list — don't hand-roll unsupported middleware or shell out.
