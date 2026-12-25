---
name: punk-port-api
description: Use when porting an existing HTTP JSON API from Go, Node/TypeScript, Flask, Rust, Gleam, or Roc to punk-lang (platform "server"). Covers inventory, gap checks, freezing behaviour as black-box HTTP tests, mapping onto punk, and verifying route by route.
---

# Port an HTTP JSON API to punk

Port by freezing observable HTTP behaviour first, then mapping types, policies,
and routes into punk's `server` platform using the ADR 0025 API (`Need`,
`Http.with*`, `Http.recover!`). Never drop into local `.roc` files (`P103`).

## Steps

1. **Inventory & check gaps.** List every route (method, path, params), request
   and JSON response shape, status code, database table/collection and query,
   auth/ownership rule, config/secret, background work, and existing test. Check
   the **Gap list** below first: if the app needs anything listed there, stop
   and report the gap instead of building a workaround.
2. **Freeze behaviour first.** Write or collect black-box HTTP tests against
   the source app (200/201/204 payloads, 400 validation errors, 401 bad/missing
   tokens, 404/ownership boundaries, sorting, persistence across restarts)
   before writing punk code.
3. **Read the card & scaffold.** Read `sources/<lang>.md` (`go`, `node`, `flask`,
   `rust`, `gleam`, or `roc`) and `src/punk/llms.txt`. Create the skeleton with
   `punk new server --db postgres <name> <dir>` (or `--db mongo`, or no `--db`).
4. **Map shared foundations.**
   - *Settings & secrets:* define `Settings` and `settings : Config.Decoder
     Settings` (`Config.secret`, `Config.signingKey`), list every env var in
     `pub const SETTINGS` in `.punk/host/src/lib.rs`, and declare `[packages]`
     and `[capabilities.*]` in `punk.toml` (see source cards for `punk-jwt`).
   - *Data & policies:* model SQL data as `table` declarations with all four
     RLS policies (`read`, `insert`, `update`, `delete`) and run
     `punk check --schema src/Main.punk` (`punk-migration` skill), or declare
     Mongo collections/validators. `Owner::migrate` manages `schema.sql` and RLS
     on its own schema: migrate existing data into it cleanly.
   - *Request boundary:* wrap auth in `Need.custom`, JSON decoding in
     `Need.body (D.parse decoder)`, and storage failures in `Http.recover!`.
5. **Port one route at a time.** Add a tag to `type Route` and a branch to
   `toRoute`, dispatch via `Http.with!` / `Http.with2!` / `Http.with3!` to a
   `!` handler returning `Result Response _`, and reply with `Http.json`,
   `Http.problem`, or `Http.noContent`. Run `punk-check-loop` after each route.
6. **Verify.** Add pure `expect` checks (routes, decoders, encoders) and
   `expect!` / `Sim` tests (`punk test`), then build `.punk/host` and run the
   frozen black-box HTTP tests against the punk server until every check passes.

## Gap list

Stop and report a gap if the source app requires any of these (`server` platform):

- **Streaming HTTP:** WebSockets, SSE, or chunked/streaming bodies (requests and
  responses are buffered in memory, default 1 MiB request cap).
- **Files & uploads:** `multipart/form-data`, file uploads, or filesystem access
  (no file capability on `server`).
- **Background work:** cron, schedulers, queues, worker threads, or pub/sub
  (handlers only answer incoming requests).
- **Crypto & middleware gaps:** asymmetric JWTs (RS256/ES256/JWKS), password
  hashing (bcrypt/Argon2), sessions/cookies, CORS, or rate limiting. *(HS256
  JWTs work via `Config.signingKey` + `Secret.verifyHmacSha256!` + `punk-jwt`,
  and an app issues its own with `Secret.signHmacSha256!` + `Jwt.unsigned`/`Jwt.signed`;
  outbound HTTP works via `HttpClient` + `[capabilities.http]` with SSRF rules.)*
- **Unsupported stores/protocols:** only Postgres, Mongo, and `Kv` exist (no
  MySQL, SQLite, Redis, gRPC, GraphQL; `Kv` lacks scans and Hermit persistence;
  Mongo `group` uses one key with no `$unwind`).
- **Dynamic SQL:** runtime-built queries or session/role `SET` (`P301`, `P303`).

## Rules

- Keep routing, validation, queries, and JSON codecs pure; keep `!` at the edge.
- Call out every `punk.toml` change, table policy, and host `SETTINGS` edit for
  review. If a port exposes an unlisted platform gap, file a new issue.
