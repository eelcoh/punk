# json: Elm-style JSON for punk

`Decode` and `Encode` as Elm's `Json.Decode` and `Json.Encode`, written in
punk itself. Decoders are written by hand: what the JSON looks like is part of
the program, nothing is derived from a type.

```
app [main!] { Platform: platform "cli", Json: "json" }

import Json.Decode as D
import Json.Encode as E

type alias Link = { url : Str, created : Int }

link : D.Decoder Link
link =
    D.map2 (fn url created = { url, created })
        (D.field "url" D.string)
        (D.field "created" D.int)

encodeLink : Link -> Str
encodeLink l =
    E.object [("url", E.string l.url), ("created", E.int l.created)]
        |> E.encode 0

-- D.decodeString link "{\"url\": \"https://x.org\", \"created\": 7}"
--     == Ok { url = "https://x.org", created = 7 }
```

| Module | What |
|--------|------|
| `Value` | the type `Value` (`JNull`, `JBool`, `JNumber Str`, `JString`, `JArray`, `JObject`), `Value.parse : Str -> Result Value Str`, `Value.encode : Int -> Value -> Str` |
| `Decode` | `Decoder a`, `Error`, `decodeString`, `decodeValue`, `errorToString`; `string int float dec bool null value`; `list keyValuePairs field at index maybe nullable oneOf`; `succeed fail map map2 ... map8 andMap andThen lazy` |
| `Encode` | `encode`, `string int float dec bool null list object dict` |

Differences from Elm:

- The modules are `Decode` and `Encode` of the package `json`
  (`import Json.Decode as D`), not `Json.Decode`: Roc reserves the name `Json`.
- `D.andMap` (from `elm-community/json-extra`) needs a function curried by
  hand, one `fn` in parentheses per field:
  `D.succeed (fn title = (fn body = { title, body })) |> D.andMap (D.field "title" D.string) |> D.andMap (D.field "body" D.string)`.
  Up to eight fields, `map2` to `map8` are simpler.
- `D.lazy (fn _ = tree)` makes a recursive decoder, as in Elm; its function
  gets `{}` rather than `()`.
- A number keeps its text (`JNumber "2.5e3"`): `D.int` reads it as a 64-bit
  integer, `D.float` as an `F64` and `D.dec` as an exact `Dec` (`12.50`), so a
  large integer or an amount of money is never rounded.
- `Encode.float` gives `null` for NaN and the infinities, as Elm does.

The parser is strict JSON (RFC 8259): no comments, no trailing commas, no
leading zeros, `\u` escapes with surrogate pairs, and text that must be UTF-8.
Arrays and objects nest at most 128 levels deep; deeper is an error
(RFC 8259 lets a parser set such a limit). The parser recurses once per level,
and a server handles a request on a 256 KiB stack: without the limit an
800-byte body of `[[[[...` would overflow it and stop the server.

`examples/json/json.punk` shows all of it and is a golden test.

## Using from another package

Apps keep `Json` automatically without listing it. Another punk package that
needs JSON depends on the published [`eelcoh/punk-json`](https://github.com/eelcoh/punk-json)
release by URL and hash (pinned in `packages/json/published.txt`):

```toml
[packages]
Json = "https://github.com/eelcoh/punk-json/releases/download/v1.0.0/FA8DK1AmiXSuYnfanj9Po5aqmhAhgmksmj7Z9uZSjZyT.tar.zst"
```

## Publishing updates

`packages/json/` in this repository is the single source of truth;
`eelcoh/punk-json` is built from it using the `punk new package` release
workflow.

Two checks keep them aligned without blocking PRs that edit `packages/json/`:

- `test/golden.sh` checks that `packages/json/published.txt` is a well-formed
  `eelcoh/punk-json` bundle URL and that its release version matches
  `packages/json/punk.toml` (cheap and deterministic).
- `.github/workflows/punk-json-drift.yml` runs weekly (Mondays 06:37 UTC, plus
  manual `workflow_dispatch`), unpacks the published bundle, compares its
  `main.roc` and `*.punk` source bytes against `packages/json/`, and opens or
  updates the issue **"punk-json is behind packages/json"** when they drift.

### Who releases, and where

A maintainer with push access to `eelcoh/punk-json` (Eelco, or an agent when
`eelcoh/punk-json` is attached to its GitHub token) copies the sources there
and pushes the release tag in `eelcoh/punk-json`.

To resolve a drift issue (or release a change to `Value.punk`, `Decode.punk`,
or `Encode.punk`):

1. Copy `packages/json/{Value,Decode,Encode}.punk` verbatim into `src/` of
   `eelcoh/punk-json` (and regenerate `src/main.roc` with
   `punk check --schema punk.toml` if `exposes` changed).
2. In `eelcoh/punk-json`, run:
   ```sh
   find src test -type f -name '*.punk' -exec punk fmt --check {} +
   punk test test/PackageTest.punk
   ```
3. Run `punk bump` in `eelcoh/punk-json`, commit `"Release <version>"`, tag
   `v<version>`, and push `main` and `v<version>`.
   `eelcoh/punk-json/.github/workflows/release.yml` runs `punk bump --check`,
   `punk fmt --check`, `punk test test/PackageTest.punk`, `punk bundle`, and
   attaches `<hash>.tar.zst` to the GitHub release.
4. In `eelcoh/punk`, update `packages/json/punk.toml` (`version`),
   `packages/json/published.txt`, this README, and `src/punk/llms.in.md`, then
   run `python3 src/punk/gen_llms.py`.
