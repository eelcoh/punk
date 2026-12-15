# Porting from Rust to punk

Covers `axum` + `sqlx` JSON APIs on PostgreSQL.

## Idiom mapping

| In Rust (`axum` / `sqlx`) | In punk |
|---|---|
| `Router::new().route("/notes/{id}", get(show))` | `type Route` tag + `case (Http.method req, Http.segments req)` in `toRoute` |
| `Path(id): Path<Uuid>` | `(Get, ["notes", id]) -> Maybe.map ShowNote (Uuid.fromString id)` |
| `FromRequestParts` extractor (`AuthUser`) | `Need.custom (fn req = ...)` passed to `Http.with!` / `Http.with2!` |
| `Json<T>` extractor (`serde::Deserialize`) | `Need.body (D.parse decoder)` (invalid JSON or missing/wrong field -> 400) |
| `Json(val)` / `(StatusCode, Json)` / `StatusCode::NO_CONTENT` | `Http.json status (E.encode 0 val)` / `Http.noContent` |
| `Result<impl IntoResponse, AppError>` + `?` | `Result Response _` + `try` + `Http.recover!` (`PgErr`, `RowErr`) |
| `sqlx::query_as!` + `WHERE owner = $2` | `table` with RLS policies (`read`, `insert`, `update`, `delete`) + `Db.runAs! user` |
| `sqlx::migrate!` | `punk check --schema src/Main.punk` -> `src/schema.sql` + `Owner::migrate` |
| `envy` / `dotenvy` + `State<AppState>` | `Config.Decoder Settings` (`Config.secret`, `Config.signingKey`) + `SETTINGS` in `lib.rs` |
| `#[tokio::test]` + `tower::ServiceExt` | Pure `expect` + `expect!` with `Sim.request!`, `Sim.signedToken!`, `Sim.migrate!` |

## HS256 JWT auth & settings

Add `Json` and `Tokens` (`https://github.com/eelcoh/punk-jwt/releases/download/v0.1.0/Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT.tar.zst`)
under `[packages]` in `punk.toml`, list `"JWT_KEY"`, `"JWT_ISSUER"`, `"JWT_AUDIENCE"`
in `SETTINGS` in `.punk/host/src/lib.rs`, decode with `Config.signingKey` / `Config.text`,
and verify via `Need.custom` (`Jwt.prepare` -> `Jwt.macInput` ->
`Secret.verifyHmacSha256!` -> `Jwt.finish`).

## Usual traps

- **Writing app logic or tests in `.punk/host/`:** Keep `.punk/host/` as thin
  wiring only (`SETTINGS` + host capabilities). All endpoints, SQL, JSON, and
  tests (`expect!` / `simulations`) belong in `.punk` files (`punk-endpoint` skill).
- **Syntax habits:** `?` becomes prefix `try`, `Option`/`Some`/`None` become
  `Maybe`/`Just`/`Nothing`, `match x { A => ... }` becomes `case x of A -> ...`,
  and semicolons/braces go away (4-space indentation, `punk fmt` formats).
- **`&str` / `String` / borrowing:** All strings are garbage-collected `Str`;
  no lifetimes, clones, or `Arc<State>`.
- **Tower middleware & background tasks:** `tokio::spawn`, background tasks,
  rate-limiting layers, or `multipart` aren't in the `server` platform — check the `SKILL.md` gap list.
- **Numeric `numeric` columns:** Map `rust_decimal` / `BigDecimal` to punk's `Dec` (`D.dec`, `E.dec`, `Row.dec`).
