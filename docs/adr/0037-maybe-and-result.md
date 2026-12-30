# ADR 0037: Maybe for Absence, Result for Failure

- **Status**: Accepted (2026-12-30)
- **Context**: Eelco's question whether `Maybe` can be an alias of `Result` (2026-12-30), and his request to check the rule against every standard library
- **Related**: [ADR 0021](0021-keep-roc-as-backend.md) (what the shadow checker may decide), [ADR 0034](0034-punk-language-and-backends.md) (punk owns the language), [ADR 0036](0036-strict-arithmetic.md) (arithmetic failure is a `Result`)

## Summary

- One rule: a function returns `Maybe` when the answer can be "there is none",
  and `Result` when something went wrong and the reason matters.
- `Maybe` and `Result` stay two types. `Maybe` does not become an alias.
- The platforms and packages already follow the rule. The built-in modules
  inherited from Roc don't: lookups such as `List.get` and `Dict.get`, and
  reading a number from text, move to `Maybe`. `List.filterMap` takes a
  function that returns a `Maybe`.
- `??` is removed. It is Roc's operator, came through the translator without
  being documented, and no punk code uses it.
- `try` stays for `Result` only.

## Context

punk's built-in modules mix two origins. The functions the translator adds for
Elm's names return `Maybe`; the ones passed through from Roc return `Result`:

```punk
List.head []  -- Nothing
List.first [] -- Err ListWasEmpty

String.toInt "x" -- Nothing
I64.fromStr "x"  -- Err BadNumStr
```

The reference has to explain this as a difference by origin ("Roc's functions
return `Result`; the Elm-only ones return `Maybe`"). A reader can't derive it.

The mix also has a cost in programs. `List.filterMap` is Roc's `keep_oks` and
refuses a `Maybe`, so 9 of the 28 calls in one repository invent an error
that is thrown away at once:

```punk
|> List.head
|> Maybe.map .id
|> Result.fromMaybe NoTeam -- only because filterMap wants a Result
```

Another program defines Elm's `filterMap` again for itself.

## The rule

> Can the answer be "there is none"? Return `Maybe`.
> Did something go wrong that the caller may want to report? Return `Result`.

`Kv.get! : Str => Result (Maybe Str) [KvErr Str]` shows both: the store can
fail, and a store that works may not have the key.

An error type with one tag and no data (`NotFound`, `ListWasEmpty`) is the
sign to look for: it often says nothing `Nothing` doesn't. It is a sign and not
the rule. `Err Overflow` has that shape too, but there an operation failed, and
ADR 0036 relies on the name being passed on with `try`.

## The libraries against the rule

Checked: every signature with `Maybe` or `Result` in the built-in modules,
the five platforms (`cli`, `server`, `tui`, `browser`, `text`) with the shared
UI layer, and the packages `Json` and `Markdown`. `text` has none.

### Already right

| Where | `Maybe` | `Result` |
| --- | --- | --- |
| Built-in, Elm names | `List.head`, `tail`, `maximum`, `minimum`, `String.toInt`, `String.uncons` | |
| Built-in, from Roc | | `Str.fromUtf8` and the other decoders (the error holds the position), `Int.checked*` and the `*Try` conversions, `List.mapTry`, `keepIfTry`, `foldTry`, digests from bytes or hex |
| `cli` | `Env.get!` | `File.read!`, `File.write!` |
| `server` | `Http.header`, `Uuid.fromString`, `Time.fromIso8601`, nullable columns, fields and settings, the row of `Db.first`, `Postgres.row!`, `Mongo.first!` and the value of `Kv.get!` | every database, key-value and HTTP call, `Config.decode`, `Need.body` |
| `tui`, `browser` | `Events.onKey`, `onPress`, `placeholder`, `selected`, the timeout of a request, `Storage.get`, `RemoteData.toMaybe` | files, host commands, `Storage.set`, the clipboard, decoders of replies |
| `Json` | `Decode.maybe`, `Decode.nullable` | `Decode.decodeString`, `parse`, `decodeValue`, `Value.parse` |
| `Markdown` | internal lookups | |

No function of a platform or package has to change.

### Wrong today, moves to `Maybe`

| Module | Functions | Error it has now |
| --- | --- | --- |
| `List` | `first`, `last`, `min`, `max`, `getWrap` | `ListWasEmpty` |
| `List` | `get`, `subscript` | `OutOfBounds` |
| `List` | `findFirst`, `findLast`, `findFirstIndex`, `findLastIndex`, `splitFirst`, `splitLast` | `NotFound` |
| `List` | `filterMap`: the function it takes returns a `Maybe`, as in Elm | |
| `Dict` | `get`, `subscript` | `KeyNotFound` |
| `Dict` | `update`: the function goes from `Maybe v` to `Maybe v`, as in Elm | `Missing` |
| `Str` | `splitFirst`, `splitLast`, `dropPrefixCaselessAscii` | `NotFound` |
| `Iter` | `min`, `max`, `product`, `lenIfKnown` | `IterWasEmpty`, `Unknown` |
| every number type | `fromStr` | `BadNumStr` |

`List.keepOks` and `List.keepErrs` stay as they are, for lists of results.

### Doubtful cases

| Case | Proposal | Why |
| --- | --- | --- |
| A number from text (`I64.fromStr`) | `Maybe` | `BadNumStr` says no more than "this isn't one", and `String.toInt`, `Uuid.fromString` and `Time.fromIso8601` already return `Maybe`. The cost: `List.mapTry U64.fromStr` needs an error of its own. |
| Changing an element that isn't there (`List.set`, `replace`, `update`, `swap`, `insert`, and the range functions) | stays `Result` | The caller asked for a change that could not be made; that is a failed operation, not an absent value. |
| `fromStrPrefix`, `fromUtf8Prefix` | stays `Result` | The error tells "not a number" from "too large". |
| Reading a number from bytes at an offset (`fromLeBytes`) | stays `Result` | Decoding of binary data, next to the other decoders. |
| `F64.sqrtTry`, `*Try` conversions, `checked*` | stays `Result` | Arithmetic that failed (ADR 0036). |

## Can a beginner see the rule?

Not today: `List.head` and `List.first` do the same and return different types.

After the change, mostly:

- **From the type: yes.** `Maybe a` reads as "may not be there". Every
  remaining `Result` has an error that says something.
- **From the name: partly.** `get`, `first`, `last` and `find...` look
  something up and give a `Maybe`; `checked...`, `decode...` and `...Try` give
  a `Result`. But `Uuid.fromString` gives a `Maybe` and `Str.fromUtf8` a
  `Result`, and only the type shows that.
- **From the documentation: it must say so.** The two questions of the rule go
  into the reference and the tutorial, with `Kv.get!` as the example.

One weak spot stays outside this ADR: `List.first`/`List.head`, `List.max`/
`List.maximum`, `List.min`/`List.minimum` and `I64.fromStr`/`String.toInt`
become pairs of names for one function. Dropping one of each is a separate
decision about names.

## Options considered

**A. `Maybe a` as an alias of `Result a (Nothing)`.** Built and tried with
v0.1.12: `try`, `filterMap` and the check for missing cases all work. Rejected:

- It doesn't remove the mix. `Err ListWasEmpty` and `Err Nothing` are still
  different types, so the libraries need the same changes.
- `Just 3` and `Ok 3` become two spellings of one value, or `Just` and
  `Nothing` leave the language.
- `try` on a lookup passes on `Err Nothing`, which doesn't say what was missing.
- The platform code for nullable columns, headers and settings, which is
  written against `Just` and `Nothing`, has to change.

**B. `Result` everywhere, no `Maybe`.** One type fewer, but an optional record
field or nullable column would be an error that isn't one. It also moves away
from Elm.

**C. Keep the mix and document it.** What happens today.

**D. Two types and one rule (chosen).**

## Decision

### 1. The built-in modules follow the rule

The functions under [Wrong today](#wrong-today-moves-to-maybe) change type.
The translator already wraps Roc functions this way (`List.head` is
`List.first` with its result turned into a `Maybe`), so this needs no change
to the Roc fork. The functions must keep working as values, in pipelines and
partially applied.

All of them change in one release. A library that is half changed would be
harder to follow than the mix is today.

`Maybe.map2` is added. It is missing (P702), although the shadow checker's
prelude lists it.

### 2. `??` is removed

`??` came from Roc. It is in the translator's operator table but not in the
reference, and it works on a `Result` only. There is no use of it in the
`.punk` files or documentation of punk, crossload, voetbalpool-monorepo or
eelcoh.github.io. Only the compiler's own source has it.

The parser rejects it with a message that names the replacement, as it does
for a postfix `?`:

```punk
port = settings.port |> Maybe.withDefault 8080
```

There is no automatic fix, because the translator doesn't know whether the
value is a `Maybe` or a `Result`. The shadow checker, which assumes `??` takes
a `Maybe`, loses its case for it.

### 3. `try` stays for `Result`

`try` becomes Roc's `?`, which accepts a `Result` only. Making it work for a
`Maybe` too needs the type of the expression in the translator, which ADR 0021
doesn't allow the shadow checker to supply, or a change in the Roc fork.

It is also not needed. When absence is a failure for the caller, the caller
names it, and the error says more than `ListWasEmpty` did:

```punk
firstLine : List Str -> Result Str _
firstLine lines =
    line = try (List.first lines |> Result.fromMaybe EmptyOrder)

    Ok (String.trim line)
```

A function that returns a `Maybe` itself uses `Maybe.map`, `Maybe.andThen` or
`case`. The error for `try` on a `Maybe` now speaks of Roc's `?` and a `Try`;
it should point to `Result.fromMaybe`.

### 4. New library functions are checked

A test lists every built-in, platform and package function that returns a
`Result` whose error is a single tag without data. Each is either changed or on
a list in the test with its reason (`Overflow`, `OutOfBounds` of `List.set`).
A new Roc pin or a new platform function can't bring the mix back unnoticed.

## Consequences

- This breaks programs. In the `.punk` files of the repositories above there
  are 66 calls of the functions that change: 19 of `fromStr`, 18 of
  `List.findFirst`, 16 of `List.get` and 13 of the others. There are also 30
  uses of the name `List.filterMap`. (Counted by searching the text, so a few
  either way.)
- Most changes are `Ok x` to `Just x`, `Err _` to `Nothing`, and
  `Result.withDefault` to `Maybe.withDefault`. The compiler reports each as a
  type mismatch, with a hint where the call and the old use of its result are
  together (criterion 7). `punk fix` can't do it, because it doesn't know the
  types.
- Code that passes a lookup error on with `try` has to name the error.
- JSON, stored data and the interface between programs and their hosts don't
  change.
- The difference by origin disappears from "Differences from Elm"; "Differences
  from Roc" gets a row.

## Implementation acceptance after Eelco accepts this ADR

1. Each changed function has a test for the present and the absent case, and
   one as a function value, in a pipeline and partially applied.
2. `??` is rejected at its position, with the replacement in the message.
3. `try` on a `Maybe` gives an error that names `Result.fromMaybe`.
4. The test of decision 4 runs in CI.
5. The shadow checker's signatures match the new types.
6. Packages, examples, tutorial, skills, `llms.in.md` and the generated
   `llms.txt` change in the same pull request, with a migration note in
   `CHANGELOG.md`. `Json` gets a new release, since programs pin it by URL.
   crossload, voetbalpool-monorepo and eelcoh.github.io follow when they move
   to that release.
7. `punk check` gives a hint when the result of a changed function is matched
   with `Ok`/`Err` or passed to a `Result` function directly, also in a
   pipeline: "`List.get` returns a `Maybe` since v0.1.x: use `Just` and
   `Nothing`", with the real version. It goes by the resolved name (ADR 0029)
   and needs no types, so a result that is stored or passed on first gets only
   the type mismatch.
