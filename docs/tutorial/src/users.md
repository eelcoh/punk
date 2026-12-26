# Users with tokens

One API key lets everyone who has it do everything. A real API has users:
each note gets an **owner**, everyone can still read every note, but only
the owner can remove it. Who a user is comes from a **JSON Web Token**
(JWT), which an identity provider issues once someone has signed in. A
client sends it with every request that writes:
`Authorization: Bearer <token>`.

The server checks three things about a token:

- **the signature**: an HMAC-SHA256 of the token with a key that the
  server and the identity provider share (HS256);
- **who issued it, and for whom**: its `iss` and `aud`;
- **its time**: it must not have expired (`exp`), and must not be early
  (`nbf`).

A token that passes is a user: its `sub` (subject) is the user's id.

The app after this page is
[`examples/tutorial/notes-users/src/Main.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes-users/src/Main.punk).

## A package

Reading a token is pure work, and it doesn't belong to the platform:
[punk-jwt](https://github.com/eelcoh/punk-jwt) is a punk package that does
it. Packages come by URL, under `[packages]` in `punk.toml`:

```toml
[packages]
Tokens = "https://github.com/eelcoh/punk-jwt/releases/download/v0.2.0/B9WchNmg7SMa1pnS2ZRR41QCuuBW5jgJvWUoe7fVCnwr.tar.zst"
```

The file name in the URL is the BLAKE3 hash of the package. The compiler
downloads it the first time, checks the hash, and keeps it in its cache,
so the URL pins exactly that code. A new version is a new URL. Use only
packages you trust: a package can't do effects, but a wrong answer from
`Jwt` is a wrong user.

Then import its module, as you imported `Json.Decode`:

```punk
import Tokens.Jwt as Jwt
```

## The settings

The API key goes, and three settings come in its place:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:settings}}
```

`Config.signingKey` reads a `Secret`, as `Config.secret` does, but it also
wants at least 32 bytes: a short key is easy to guess, so the server doesn't
start with one. `Jwt.Policy` says which issuer and audience the app
accepts, and the type of token (`typ`).

In `.punk/host/src/lib.rs` the server now passes those three settings, and no
`API_KEY`:

```rust
pub const SETTINGS: &[&str] = &["JWT_KEY", "JWT_ISSUER", "JWT_AUDIENCE"];
```

## An owner for each note

Add `owner` to the note, and make the policies functions of the user:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:table}}
```

`insert fn user note = note.owner == user.id` means a user can only
write notes of their own; `delete` the same for removing them. Postgres
keeps to this, not the app: each policy becomes a row-level security
policy in `schema.sql`.

The notes already in the database need an owner, so this is a migration
again. Put it after the table, as on the migration page:

```punk
migrate notes
    fn old = { old | owner = "" }
```

The old notes belong to nobody: the empty owner never matches a user, so
everyone reads them and nobody removes them. Write version 3, and then
remove the `migrate` again:

```sh
punk check --schema src/Main.punk
# src/schema.sql: version 3:
#   notes: owner added, '' for the rows there are
```

## The user of a request

`user!` turns a request into a `User`, or says what was wrong with its
token:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:user}}
```

The steps:

1. `Jwt.prepare` reads the token: three parts, base64url, with an HS256
   header. It doesn't trust the claims yet.
2. `Secret.verifyHmacSha256!` checks the signature. The server computes
   it, and compares in constant time. The key stays a `Secret`: no code of
   the app ever sees its bytes.
3. `Jwt.finish` reads the claims, but only when the signature was right,
   and checks issuer, audience and time against `config.policy` and the
   clock.

Each step can fail, and `try` stops at the first failure with its
`Jwt.Error`. The client gets a `401` that doesn't say which check failed;
the log does.

## Run the queries as the user

The routes that write ask for the user first. `signedIn` turns token
validation into a request need. The create route then decodes its body with
`Need.body (D.parse newNote)`. If both checks fail, the response is a 401
because authorization runs first. Each handler receives typed values.
`Http.recover!` maps storage failures at the request boundary. Error
responses use `application/problem+json` with a title and status.

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:routes}}
```

and run their queries with `Db.runAs! user` instead of `Db.run!`:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:handlers}}
```

Postgres now knows the user of each query. When Bob deletes Ada's note,
the policy hides it from his `DELETE`, nothing is removed, and the app
answers `404`, as if there were no such note.

```sh
punk check src/Main.punk
punk test src/Main.punk
```

## Run it

Make a key, and pick an issuer and an audience:

```sh
export JWT_KEY=$(openssl rand -hex 32)
export JWT_ISSUER=https://auth.example
export JWT_AUDIENCE=notes
punk run
```

In production an identity provider signs the tokens. To try it, sign one
yourself, for the user `ada`, valid for an hour:

```sh
b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
header=$(printf '{"alg":"HS256","typ":"JWT"}' | b64)
claims=$(printf '{"iss":"%s","aud":"%s","sub":"ada","exp":%d}' \
    "$JWT_ISSUER" "$JWT_AUDIENCE" $(( $(date +%s) + 3600 )) | b64)
signature=$(printf '%s.%s' "$header" "$claims" \
    | openssl dgst -sha256 -hmac "$JWT_KEY" -binary | b64)
TOKEN="$header.$claims.$signature"
```

```sh
curl -s localhost:8080/notes -d '{"title": "No token", "body": "..."}'
# {"title":"this needs a valid token","status":401}
curl -s localhost:8080/notes -H "Authorization: Bearer $TOKEN" \
    -d '{"title": "Mine", "body": "from ada"}'
# {"id":"...","title":"Mine","body":"from ada","created":"...","owner":"ada"}
```

## Test it

The tests sign their own tokens, with the test key: `Sim.signedToken! key
claims` makes an HS256 token of the claims. A request as a user is then one
line in a test:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:as-user}}
```

[`src/Main.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/notes-users/src/Main.punk)
checks these cases:

- a missing, malformed, unsigned, expired, wrongly signed token, or one for
  another issuer or audience, is a `401` and writes nothing;
- Bob can read Ada's note but not remove it, and Ada can;
- the server doesn't start without the three settings or with a short key
  (an `expect` with `Config.decode`);
- the migration gives the old notes no owner.

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:expect-token}}
```

This API takes tokens from another service. An app that issues its own signs
them with the same key: `Jwt.unsigned` checks a `Jwt.Grant` (which always has
an expiry) and gives the bytes to sign, `Secret.signHmacSha256!` computes the
MAC in the server, so the key stays out of the app's code, and `Jwt.signed`
puts the token together. The last test signs a token that way and the app
accepts it:

```punk
{{#include ../../../examples/tutorial/notes-users/src/Main.punk:expect-signed}}
```

```sh
punk test
git add -A
git commit -m "Notes: users with JSON Web Tokens"
```

Next: [simulations](simulations.md): time, outages and requests at the same time.
