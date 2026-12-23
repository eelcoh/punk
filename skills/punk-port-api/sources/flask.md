# Porting from Flask to punk

Covers Python Flask and SQLAlchemy (or `psycopg`) JSON APIs on PostgreSQL.

## Idiom mapping

| In Flask | In punk |
|---|---|
| `@app.route("/notes/<uuid:id>", methods=["GET"])` | `type Route` tag + `case (Http.method req, Http.segments req)` in `toRoute` |
| `<uuid:id>` converter -> 404 | `(Get, ["notes", id]) -> Maybe.map ShowNote (Uuid.fromString id)` |
| `@require_auth` decorator + `flask.g.user` | `Need.custom (fn req = ...)` passed to `Http.with!` / `Http.with2!` |
| `request.get_json(force=...)` + Pydantic/marshmallow | `Need.body (D.parse decoder)` (bad UTF-8/JSON/fields -> 400) |
| `jsonify(...)`, `status` | `E.object [...]` -> `Http.json status (E.encode 0 val)` or `Http.noContent` |
| `abort(404)` / `@app.errorhandler` | Return `Result Response _` (`try`) + `Http.problem` + `Http.recover!` |
| SQLAlchemy `db.Model` + `session.query` | `table` with RLS policies (`read`, `insert`, `update`, `delete`) + `Db` |
| `db.session.begin()` | `Db.transaction! (fn _ = ...)` / `Db.transactionAs! user (fn _ = ...)` |
| Alembic migrations | `punk check --schema src/Main.punk` -> `src/schema.sql` + `Owner::migrate` |
| `app.config.from_prefixed_env()` | `Config.Decoder Settings` (`Config.secret`, `Config.signingKey`) + `SETTINGS` in `lib.rs` |
| `pytest` + `app.test_client()` | Pure `expect` + `expect!` with `Sim.request!`, `Sim.signedToken!`, `Sim.migrate!` |

## HS256 JWT auth & settings

Add `Tokens` to `punk.toml` (`Json` comes with punk):

```toml
[packages]
Tokens = "https://github.com/eelcoh/punk-jwt/releases/download/v0.1.0/Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT.tar.zst"
```

List the env var names in `.punk/host/src/lib.rs` (`SETTINGS`), read them with
`Config.signingKey "JWT_KEY"` and `Config.text`, and verify via `Need.custom`
(`Jwt.prepare` -> `Jwt.macInput` -> `Secret.verifyHmacSha256!` -> `Jwt.finish`).

## Usual traps

- **Thread-local `request` and `g`:** Punk has no ambient request globals or
  decorators. Pass `Need`s explicitly with `Http.with!` / `Http.with2!` / `Http.with3!`.
- **ORM lazy loading & N+1 queries:** `table` queries compile to one SQL
  statement with explicit `Db.join` / `Db.leftJoin`; there is no lazy relation access.
- **Sessions & exceptions:** Cookies, Jinja templates, `abort()` exceptions,
  and Werkzeug file uploads aren't in the `server` platform — check the `SKILL.md` gap list.
- **Truthiness & `None`:** Empty strings or `0` are not falsy; use `Maybe` (`Just` / `Nothing`) and explicit comparisons.
- **No `while`/`for` comprehensions:** Replace `[encode(n) for n in notes]` with `List.map encodeNote notes`.
