# Porting from Go to punk

Covers `net/http`, `chi`, `database/sql`, and `pgx` JSON APIs on PostgreSQL.

## Idiom mapping

| In Go | In punk |
|---|---|
| `mux.HandleFunc("GET /notes/{id}", h)` | `type Route` tag + `case (Http.method req, Http.segments req)` in `toRoute` |
| `r.PathValue("id")` + UUID regexp | `(Get, ["notes", id]) -> Maybe.map ShowNote (Uuid.fromString id)` |
| Auth middleware `func(next) http.Handler` | `Need.custom (fn req = ...)` passed to `Http.with!` / `Http.with2!` |
| `json.Unmarshal` + nil pointer checks | `Need.body (D.parse decoder)` (invalid JSON or missing field -> 400) |
| `json.NewEncoder(w).Encode` with tags | `E.object [("id", E.string ...)]` -> `Http.json status (E.encode 0 val)` |
| Error response JSON helper | `Http.problem status message` (RFC 9457) or `Http.noContent` (204) |
| `if err != nil { storageFailed(w, err) }` | Return `Result Response _` with `try`; handle `PgErr` / `RowErr` in `Http.recover!` |
| `pgx` query with `WHERE owner = $2` | `table` with RLS policies (`read`, `insert`, `update`, `delete`) + `Db.runAs! user` |
| `//go:embed migrations/*.sql` + `schema_migrations` | `punk check --schema src/Main.punk` -> `src/schema.sql` + `Owner::migrate` |
| `os.LookupEnv` + startup check list | `Config.Decoder Settings` (`Config.secret`, `Config.signingKey`) + `SETTINGS` in `lib.rs` |
| `testing.T` + `httptest` / Postgres harness | Pure `expect` + `expect!` with `Sim.request!`, `Sim.signedToken!`, `Sim.migrate!` |

## HS256 JWT auth & settings

Add `punk-jwt` in `punk.toml` under `[packages]` and list every env var in
`.punk/host/src/lib.rs` (`pub const SETTINGS: &[&str] = &["JWT_KEY", "JWT_ISSUER", "JWT_AUDIENCE"];`):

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

Verify in `Need.custom`: `try Jwt.prepare token` -> `Jwt.macInput unchecked` ->
`Secret.verifyHmacSha256! signingInput mac config.jwtKey` ->
`Jwt.finish config.policy (Time.posixToMillis (Time.now! ()) // 1000) verified unchecked`.

## Routing & Postgres RLS sketch

```punk
table notes : Note
    key id
    read everyone
    insert fn user note = note.owner == user.id
    update fn user note = note.owner == user.id
    delete fn user note = note.owner == user.id

handle! : Settings -> Request => Response
handle! config req =
    Http.recover! storageFailure! (route! config) req

route! : Settings -> Request => Result Response _
route! config req =
    case toRoute req of
        Just (RemoveNote id) ->
            Http.with! (signedIn config) (fn user = remove! user id) req
```

In `punk.toml`, enable what the handlers call (`clock = true`, `random = true`,
`log = true`, and `[capabilities.postgres] notes = ["read", "insert", "delete"]`).

## Usual traps

- **`strings.CutPrefix` vs `Str.dropPrefix`:** `Str.dropPrefix "Bearer " value`
  leaves non-matching strings unchanged! Guard with `String.startsWith "Bearer " value`.
- **Zero values vs `Maybe`:** Go uses `""`, `nil`, or `*string` (`omitempty`);
  punk models optional columns and JSON fields explicitly as `Maybe a` (`D.maybe`, `E.nullable` / omitted keys).
- **Trailing slashes:** `chi`/`net/http` often register both `/notes` and `/notes/`.
  `Http.segments req` already strips leading and trailing slashes.
- **Query errors vs `404`:** `pgx.ErrNoRows` -> `Nothing` from `Db.first`;
  `tag.RowsAffected() == 0` -> `0` from `Db.runAs! user (notes |> Db.filter ... |> Db.delete)`.
- **Dynamic SQL & `WHERE` ownership:** Replace `ORDER BY` string building with
  `Db.sortBy` / `Db.sortByDescending` (`P301` forbids interpolated SQL), and enforce
  per-user writes/deletes through RLS `table` policies rather than manual `owner = $2`.
- **Timestamps & UUIDs:** `Time.toIso8601` formats `2026-11-24T12:00:00.000Z`
  (3-digit millis, UTC); `Uuid.generate!` produces v7 UUIDs, and `Uuid.toString` is lowercase.
- **No loops:** Replace `for rows.Next()` with `Db.all` (returns `List row`) and `List.map`.
