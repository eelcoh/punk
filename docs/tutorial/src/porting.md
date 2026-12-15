# Coming from another language

Moving an existing JSON API into punk-lang follows the same six steps whether
you start from Go, Node/TypeScript, Flask, Rust, Gleam, or Roc. If you work
with a coding agent, point it at the
[`punk-port-api`](https://github.com/eelcoh/punk/blob/main/skills/punk-port-api/SKILL.md)
skill; the per-language mapping cards below contain the same recipes for human
readers.

## The workflow

1. **Inventory and check gaps.** List every route, request/response shape,
   status code, table or collection, auth rule, setting/secret, background task,
   and test. Check the gap list below before writing any code.
2. **Freeze HTTP behaviour first.** Keep or write black-box HTTP tests against
   the original server (happy paths, 400 validation errors, 401 token failures,
   404 ownership rules, ordering, and persistence across restarts).
3. **Scaffold a project.** Run `punk new server --db postgres <name>` (or
   `--db mongo`, or no `--db`) and review its generated `AGENTS.md`,
   `punk.toml`, and `.punk/host/`.
4. **Map shared foundations:**
   - *Settings and secrets:* decode environment variables with
     `Config.Decoder` (`Config.secret`, `Config.signingKey`) and list their names
     in `pub const SETTINGS` in `.punk/host/src/lib.rs`.
   - *Tables and policies:* declare every SQL table with `table ...` and all
     four RLS policies (`read`, `insert`, `update`, `delete`), then generate
     `src/schema.sql` with `punk check --schema src/Main.punk`. If migrating an
     existing database, move rows into the punk-managed schema so `Owner::migrate`
     owns `schema.sql` and row-level security cleanly.
   - *Auth, bodies, and errors:* put authentication in `Need.custom`, JSON body
     decoding in `Need.body (D.parse decoder)`, and database/storage errors in
     `Http.recover!` inside `handle!`.
5. **Port one route at a time.** Add a tag to `type Route`, match `(Http.method
   req, Http.segments req)` in `toRoute`, wire `Http.with!` / `Http.with2!` /
   `Http.with3!` to handlers returning `Result Response _`, and format/check
   after each route (`punk fmt` and `punk check --json`).
6. **Verify.** Add pure `expect` checks and effectful `expect!` / `Sim` tests
   (`punk test`), then run your frozen HTTP suite against the built server.

## Platform gaps to check early

punk's `server` platform does not support everything a general web framework
offers. Stop before porting if your API depends on:

- **Streaming HTTP:** WebSockets, SSE, or streaming/chunked bodies (all bodies
  are buffered in memory, default 1 MiB limit).
- **Files and uploads:** `multipart/form-data`, file uploads, or local file I/O.
- **Background work:** cron jobs, queues, worker threads, or pub/sub.
- **Asymmetric crypto & middleware:** RS256/ES256/JWKS, password hashing
  (bcrypt/Argon2), sessions/cookies, CORS, or rate limiters. *(HS256 JWTs work
  with `Config.signingKey`, `Secret.verifyHmacSha256!`, and `punk-jwt`; outbound
  HTTP works via `Platform.HttpClient` and `[capabilities.http]`.)*
- **Other databases/protocols:** Postgres, Mongo, and `Kv` only (no MySQL,
  SQLite, Redis, gRPC, or GraphQL).
- **Dynamic SQL:** string-interpolated queries or runtime `SET` statements
  (`P301`, `P303`).

## Language cards

- [Go (`net/http`, `chi`, `database/sql`, `pgx`)](porting-go.md)
- [Node / TypeScript (Express, Fastify, `node:http`, Prisma, `pg`)](porting-node.md)
- [Flask (Python, SQLAlchemy)](porting-flask.md)
- [Rust (`axum`, `sqlx`)](porting-rust.md)
- [Gleam (`wisp`)](porting-gleam.md)
- [Roc (`basic-webserver`)](porting-roc.md)
