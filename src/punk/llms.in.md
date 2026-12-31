# punk-lang language reference

> punk-lang ("punk") is a language of its own with Elm-inspired syntax, names
> and argument order. It currently uses Roc as its compiler backend, with
> Rust hosts for its platforms. Files end in `.punk`. This file is everything
> you need to write punk programs.

punk owns its syntax, rules, documentation and package interfaces. Roc is
the current, replaceable backend and final type checker; punk's own checker
runs in shadow. Type errors still come from Roc and are translated back to
punk's source. Own type diagnostics and any backend replacement are later
steps with separate acceptance gates
([ADR 0034](https://github.com/eelcoh/punk/blob/main/docs/adr/0034-punk-language-and-backends.md)).
Compatibility with arbitrary Roc packages is not a goal; Roc packages need
reviewed punk-facing interfaces.

If you know Elm, write Elm and read the section "Differences from Elm".
Everything not listed there works as in Elm.

## Tools

`zig build` installs the `punk` command at `zig-out/bin/punk`.

| Command | What it does |
|---------|--------------|
| `punk check --json app.punk` | Type-check without building. Problems as JSON on stdout (see "Errors"). Exit code 1 when there are errors. Fast (under a second). |
| `punk check` | The same for the project of this folder, with the problems as text (`--json` works here too). At the root of a workspace: every member (see "Workspaces"). |
| `punk check --uses [--json] [app.punk]` | The place (file, line, column) of each use of a capability: what `.punk/capabilities.json` lists per module. Without a file: the app of `punk.toml`. |
| `punk fmt [app.punk ...]` | Lay files out in the one canonical form: those you name, or all of the project of this folder. `--check` only lists files that are not formatted. |
| `punk fix [app.punk]` | Apply every fix that `punk check --json` marks `machineApplicable` (such as the `as` of an import, P602) in the app and the modules it imports, then format the changed files. It only changes files inside the current directory. Without a file: the app of `punk.toml`, or each module a package exposes. |
| `punk fix --check [app.punk]` | Change nothing; exit with 1 if `punk fix` would change something or code of an older release is left (P502, P601, P602, P603, P604). For CI after an upgrade, next to `punk check`, which it doesn't replace (a type error passes it). |
| `punk fmt --stdin --path app.punk` | Format stdin to stdout, resolving imports relative to `app.punk` and leaving it untouched. |
| `punk repl` | Try an expression: it prints the value and its type in punk (`[ 2.0, 4.0 ] : List Dec`). Definitions (`f x = ...`, `type ...`) stay for the next entries; redefining one re-checks the ones after it. Pure code only (a `!` call is refused); errors are `punk check`'s, placed in the entry (`repl:1:8`). In a project (a folder with `punk.toml`, or below one) an entry can `import` the project's modules; `:reload` reads them again after an edit. `:type EXPR`, `:reload`, `:reset`, `:quit`. An unannotated number is `Dec` there: annotate (`x : Int`) for integer arithmetic. |
| `punk run [-- ARGS...]` | Run the app in the current project, passing the arguments after `--` to it. |
| `punk build` | Build the current app into `build/<app-name>`. |
| `punk docs [punk.toml]` | Write a package's public API as Markdown. |
| `punk app.punk [args]` | Build and run a file. |
| `punk test` | Run the current CLI project's `expect`s or the host tests for a server or TUI project. |
| `punk test app.punk` | Run the `expect` tests in the file. |
| `punk new cli hello`, `punk new tui counter` | A command-line or terminal app with project commands and agent instructions. |
| `punk new server hello-http` | An HTTP server with a JSON endpoint, no database, and its own `AGENTS.md` and skills. |
| `punk new server --db postgres notes` | A server with Postgres wiring, migrations and database-backed simulations. |
| `punk new text greeter` | A text module: one pure `run : Str -> Str` as WebAssembly, with a JavaScript loader. |
| `punk new browser hello` | A browser app: an `Element` page (a small form) as WebAssembly, served as static files. |
| `punk new package my-library` | A new library with a package manifest, a starter module, an API test and agent instructions. |
| `punk new workspace pool` | One repository with a server, a browser app and the library with the JSON they share. |

Work in this loop: write the file, `punk fmt` it, `punk check --json` it, fix
the first problem, repeat; then run it. Fix problems from the top: a later one
is often caused by an earlier one.

## A program

```punk
app [main!] { Platform: platform "cli" }

import Platform.Stdout as Stdout


main! _ =
    Stdout.line! "Hello"
```

`platform "cli"` names one of the platforms that come with punk: `cli`,
`server` or `tui`. In the same way `Json: "json"` names a package that comes
with punk (`json` and `markdown`). (A path to a platform's or package's `main.roc`,
relative to the `.punk` file, works too.) A file is an `app`
(it has `main!`) or a `module` (see "Modules").

An app in a folder of its own (what `punk new` makes) has no `app` header:
its `punk.toml` says the platform, the packages and which file is the app,
and that file is a module that exposes what the platform wants. App
scaffolds use `src/Main.punk`. A relative `main` or dependency path in
`punk.toml` starts at the project directory.

```punk
module Main exposing (Settings, main)

import Platform.Http as Http exposing [Request, Response]
import Json.Encode as E
```

```toml
[app]
platform = "server"
```

`main` defaults to `src/Main.punk` and `name` (the built program's name) to
the project folder's name. The packages that come with punk (`json`) need
no `[packages]` entry: `import Json.Encode as E` finds it. List only other
packages; a listed one with a bundled name (a pinned `Json`) is used
instead, and `.punk/capabilities.json` records what each package resolved
to (`{ "bundled": "<punk version>" }`, or the URL and hash).

The `app [...] { ... }` header is for a program in one file, such as a
script next to others. An app whose `punk.toml` has a platform must not
have one (P502).

## Syntax

```punk
-- a line comment
{- a block comment -}
{-| a doc comment, before a definition -}

-- A type annotation, then the definition.
answer : Int
answer =
    42


-- Functions are curried, as in Elm.
add : Int -> Int -> Int
add a b =
    a + b


-- Give a function fewer arguments to partially apply it.
inc =
    add 1


-- Separate arguments with spaces.
twice f x =
    f (f x)


-- A lambda that returns a lambda is passed as one, and is given one value
-- at a time: Just (fn title = fn body = ...) |> andMap a |> andMap b.
-- `fn title body = ...` takes both at once: to pass a function of two
-- arguments (to List.walk, List.map2, ...), write `fn acc x = ...`.
-- Known gap: a named function of two parameters passed where a function
-- of one is expected (`List.map add xs`, `Just makeUser |> andMap ...`)
-- doesn't compile yet. Write `List.map (fn x = add x) xs` for now.


-- A lambda starts with `fn`, followed by its parameters, `=` and its body.
doubleAll numbers =
    List.map (fn n = n * 2) numbers


area shape =
    case shape of
        Circle r ->
            3.14 * r * r

        Rect w h ->
            w * h


sign n =
    if n < 0 then
        -1

    else if n == 0 then
        0

    else
        1
```

Indentation is significant (4 spaces per level; tabs are an error). A body
on the next line is a block: any number of `name = value` lines and then the
result. There is no `let ... in`:

```punk
distance a b =
    dx =
        a.x - b.x

    dy =
        a.y - b.y

    F64.sqrt (dx * dx + dy * dy)
```

Names cannot be shadowed, as in Elm. A local binding, parameter or
pattern variable cannot reuse a top-level name of the module or a name
brought in by `exposing`. For example, if a module defines
`message = "outer"`, then `render message = message` is `P709` at the
parameter, with a fix that renames it (`message1`) and its uses.

Pipelines go line by line. `x |> f a` is `f a x`: the value goes last.

```punk
total =
    input
        |> String.lines
        |> List.map String.trim
        |> List.filter (fn line = not (String.isEmpty line))
        |> List.length
```

### Values

| Kind | Syntax |
|------|--------|
| numbers | `42`, `-3`, `3.14`, `0xff`, `1_000_000` |
| strings | `"text"`, interpolation `"n = ${String.fromInt n}"` (only a `Str` goes inside `${}`), `"""` multi-line `"""` |
| characters | `'a'` |
| lists | `[1, 2, 3]`, `xs ++ ys` |
| tuples | `(1, "a")`; fields `.0`, `.1`: `pair.0`, `List.map .0 pairs` |
| records | `{ name = "Ann", age = 7 }`, `person.name`, `.name` (accessor function), update `{ person | age = 8 }`, field punning `{ name, age }` |
| tags | `Red`, `Circle 2.0`, `Ok 1`, `Err (BadLine line)`, `Just x`, `Nothing`; a tag with values is a function (`List.map Just xs`) |
| unit | `()` (argument of `main!` and other effects with no input), `{}` (empty record, the result of an effect such as `Stdout.line!`) |

### Operators

`+ - * /` (`/` on floats), `//` (integer division), `%` (remainder),
`== /= < <= > >=`, `&& ||`, `not x`, `++` (lists and strings), `|>`, `<|`.
A range of numbers is `List.range 1 5` (`[1, 2, 3, 4, 5]`). Dividing or
taking a remainder by zero traps, and `I64.lowest // -1` traps too
(`I64.lowest % -1` is `0`; use `Int.checkedDiv` / `Int.checkedRem` for a
`Result`).

### Types

```punk
-- A union (custom type).
type Shape
    = Circle Float
    | Rect Float Float


type Tree a
    = Leaf
    | Node (Tree a) a (Tree a)


-- A record type.
type alias Point =
    { x : Int, y : Int }


-- Use `_` to let the compiler infer part of the type.
parse : Str -> Result (List Int) _
```

Builtin types: `Int` (64-bit, `I64`), `Float` (`F64`), `Bool` (`True`,
`False`), `Str`, `List a`, `Dict k v`, `Set a`, `Iter a`, `Maybe a` (`Just a |
Nothing`), `Result ok err` (`Ok ok | Err err`), `Order` (`LT | EQ | GT`), and
Roc's sized numbers `U8 U16 U32 U64 I8 I16 I32 I64 F32 F64 Dec`.

Your own types, tuples, records, lists and strings support `==` and can be
`Dict` keys and `Set` members: `Dict (Int, Int) Int` is the usual grid.

`Iter a` is explicit laziness for chains and conversions between `List`,
`Dict`, and `Set` via `iter` and `fromIter` (`List.iter`, `Dict.iter`,
`Set.iter`, `List.fromIter`, `Dict.fromIter`, `Set.fromIter`). Plain
`List.map` and `List.filter` remain the default style. `Set.filter`,
`Dict.filter`, `Iter.filter`, and `Iter.take` use Elm's names and types
(`Dict.filter` takes `k -> v -> Bool`, while `Dict.keepIf` takes a `(k, v)`
tuple); the Roc-derived names (`keepIf`, `takeFirst`) keep working.
`List.sort` and `List.sortBy` accept `Float`, integers, `Dec`, and custom types
that expose `compare` (for `Str` or tuples, use `List.sortWith`, such as
`String.compare`).

### Constraints and custom order

Type variables in annotations have three closed, nested constraints, written
by variable name (with an optional digit suffix such as `equatable1` or
`comparable2`):

| Variable | Accepts |
| --- | --- |
| `number` | `Int`, `Float`, `Dec`, and the sized numbers (`I8`..`I128`, `U8`..`U128`, `F32`, `F64`) |
| `comparable` | numbers and custom types whose module exposes `compare` (`Str`, tuples, and lists use `String.compare` / `List.sortWith`) |
| `equatable` | every type without a function in it (numbers, `Str`, records, tuples, lists, custom types) |

Every `number` is `comparable`, and every `comparable` is `equatable`, so write
the narrowest one (`has : equatable -> List equatable -> Bool`,
`largest : comparable -> comparable -> comparable`,
`clampAdd : number -> number -> number -> number`). A plain `a` that is compared
with `==` or `<` is a compile error.

A 0-parameter custom type `T` becomes `comparable` when the module that defines
it exposes `compare : T -> T -> Order`. Inside such a module, use
`Basics.compare` to call the built-in `compare`:

```punk
module Version exposing (Version, version, compare)


type Version
    = Version Int Int


version : Int -> Int -> Version
version major minor =
    Version major minor


compare : Version -> Version -> Order
compare (Version majorA minorA) (Version majorB minorB) =
    case Basics.compare majorA majorB of
        EQ ->
            Basics.compare minorA minorB

        order ->
            order
```

`compare`, `<`, `<=`, `>`, `>=`, `min`, `max`, `List.sort`, `List.sortBy`,
`List.maximum`, and `List.minimum` then use it across modules. There is no
automatic order on custom types, and equality/hashing stay structural: defining
`isEq` or `toHash` in a module is a compile error (`P106`). To treat different
inputs as equal (such as case-insensitive emails), keep the constructor private
and normalize in a constructor function.

### Extensible records

As in Elm, extensible records let functions read common fields from any record
that has them, and update those fields while preserving the caller's extra
fields. They work across modules:

```punk
type alias Named a =
    { a | name : Str }


greet : { a | name : Str } -> Str
greet r =
    "Hello, ${r.name}!"


bump : { a | count : Int } -> { a | count : Int }
bump r =
    { r | count = r.count + 1 }


addCount : Int -> { a | count : Int } -> { a | count : Int }
addCount n r =
    { r | count = r.count + n }


summary : { a | name : Str, count : Int } -> Str
summary r =
    "${r.name}: ${String.fromInt r.count}"


sameName : { a | name : Str } -> { b | name : Str } -> Bool
sameName left right =
    left.name == right.name
```

Extend an alias by applying it to a record type: `type alias User = Named { email : Str, count : Int }`.
Use separate row variables (`a`, `b`) when two arguments may have different
extra fields; reusing `a` forces both records to have the same shape.
A record pattern is open, as in Elm: `summary { name, count } = ...` takes any
record that has those fields, in arguments, `case` branches and local
definitions alike.

Limits and errors today:

- Record updates cannot add new fields (`You cannot add new fields to a record with the record update syntax.`) or change a field's type (`You cannot change the type of a record field with the record update syntax.`).
- Missing fields and wrong field types fail at the call site with `type mismatch` (and `Hint: This record is missing the field: ...` when a field is absent).

### Numbers and characters

A number literal gets its type from where it is used; give a top-level
value an annotation (`total : U64`) when it matters. `Int` and `I64` are the
same type, as are `Float` and `F64`. Convert between sized numbers with the
functions of the source type:

| From to | Function |
|---------|----------|
| `U64` to `Int`, `Int` to `U64` | `toInt n`, `fromInt n` |
| always fits (`U8` to `I64`, `I32` to `I64`, ...) | `U8.toI64 b`, `I32.toI64 n` |
| may not fit | `I64.toU8Try n` (a `Result`), or `I64.toU8Wrap n` (wraps around) |
| to and from text | `I64.toStr n`, `U64.fromStr s` (a `Maybe`), `String.fromInt`, `String.toInt` (a `Maybe`) |

Ordinary `+`, `-`, `*`, `//`, `%`, `modBy` and `remainderBy` trap on
overflow or a zero divisor (on the server, a trap ends only that request with
a 500, ADR 0009). `I64.lowest // -1` traps too; `I64.lowest % -1` is `0`.
Division truncates toward zero and `%` keeps the sign of the dividend
(`-7 // 2 == -3`, `-7 % 3 == -1`).

Use `Int.checkedAdd`, `Int.checkedSub`, `Int.checkedMul`, `Int.checkedDiv`
and `Int.checkedRem` when arithmetic can fail. They take the right operand
first, so `7 |> Int.checkedSub 2` gives `Ok 5` and `7 |> Int.checkedDiv 2`
gives `Ok 3`. Add, subtract and multiply return `Err Overflow`; division
returns `Err DivByZero` or `Err Overflow`; remainder returns `Err DivByZero`
(`I64.lowest |> Int.checkedRem -1` is `Ok 0`). Match on the result or
propagate the error with `try`. To let the compiler ask for this, see
"Strict arithmetic".

Every bounded integer width (`I8`, `I16`, `I32`, `I64`, `I128`, `U8`, `U16`,
`U32`, `U64`, `U128`) provides the same `checkedAdd`, `checkedSub`,
`checkedMul`, `checkedDiv` and `checkedRem` helpers (never routing `U64`
through `I64`), plus shift helpers taking a `U8` count first (`shiftLeft`,
`checkedShiftLeft`, `shiftRight`, `checkedShiftRight`, `shiftRightZf`,
`checkedShiftRightZf`; counts outside `0 .. bits - 1` give `Err OutOfRange` or
trap, left-shift overflow gives `Err Overflow` or traps). Conversions between
integer widths and to/from `F64`/`F32` (`to<T>`, `checkedTo<T>`, plus `Int` /
`Float` aliases and top-level `toInt`/`fromInt`/`toFloat`) are exact and
range-checked: out-of-range, non-finite, fractional, or inexact values return
`Err OutOfRange` in the checked form and trap in the unchecked form.

### Strict arithmetic

`punk check` reports the arithmetic that can fail, per function: each `+`,
`-`, `*`, `//`, `%`, shift and exact conversion, also as a function value
(`List.map fromInt xs`). An operation is one of three:

- **unproven**: it can trap, or punk can't show that it doesn't;
- **proven safe**: a calculation on constants that fits (`60 * 60 * 24`), or
  a conversion that always fits (`U8.toI64`);
- **checked**: a function that gives a `Result` (`Int.checkedAdd`).

`Float` arithmetic doesn't trap, so it isn't in the report. The report changes
no exit code. In `punk check --json` it is the object `arithmetic`.

A project can forbid unproven arithmetic, everywhere or in some modules, in
its `punk.toml`:

```toml
[arithmetic]
mode = "strict"                              # default "report": forbid nothing
strict-modules = ["Invoice", "Api.Checkout"] # these also when mode is "report"
```

In a strict module an unproven operation is the error `P107`, in `check`,
`build`, `run` and `test`, and in its tests too:

```punk
-- P107: '+' on Int in 'total' can fail (overflow)
total : Int -> Int -> Int
total subtotal fee =
    subtotal + fee


-- strict
total : Int -> Int -> Result Int [Overflow]
total subtotal fee =
    subtotal |> Int.checkedAdd fee
```

Give the caller the `Result`, or handle it where you know what to do. Don't
hide it behind `Result.withDefault 0`: a wrong total is worse than a trap.
punk proves constants only: `x % 2` with a variable `x`, or a division behind
`if n /= 0`, is unproven too. A function on any `number` is always unproven:
give it a type (`Int`) and checked functions, or put it in a module that isn't
strict. `Dec` has no checked functions: count in the smallest unit (cents)
with an `Int`. For a checked negation write `0 |> Int.checkedSub n`.

A strict module says something about its own code only. What it calls in a
module that isn't strict, a package, the platform or the database can still
trap, and so can memory and deep recursion. The report names what it did not
look at. In a workspace each member has its own `[arithmetic]`.

A character literal `'a'` is a number (its code). `Str.toUtf8 s` gives the
bytes of a string as `List U8`, and `'0'` compares with them, so the digit of
a byte `b` is `U8.toI64 (b - '0')`.

### `Maybe` or `Result`

Two questions decide what a function returns:

- Can the answer be "there is none"? It returns a `Maybe`: `List.get`,
  `List.head`, `List.findFirst`, `Dict.get`, `String.toInt`, `U64.fromStr`.
- Did something go wrong that the caller may want to report? It returns a
  `Result`: `File.read!`, `Str.fromUtf8`, `Int.checkedDiv`, and changing an
  element that isn't there (`List.set`).

`Kv.get! : Str => Result (Maybe Str) [KvErr Str]` shows both: the store can
fail, and a store that works may not have the key. Do the same in your own
functions.

Take a `Maybe` apart with `case`, or use `Maybe.withDefault`, `Maybe.map`,
`Maybe.map2` and `Maybe.andThen`. There is no `??`:
`port |> Maybe.withDefault 8080`. When a value that isn't there is a failure
for you, name it: `List.head lines |> Result.fromMaybe EmptyOrder`.
`Result.toMaybe` goes the other way.

### Errors are tags

Errors are tags; you do not have to declare an error type. A function that can
fail returns `Result value _` and makes up the error tags it needs:
`Err (BadLine line)`. A caller matches on them or passes them on with `try`.

### Patterns

Use patterns in `case` branches, in function and lambda parameters, and on
the left of `=`. In a list pattern, `..` matches any remaining items and
`..rest` binds them to `rest`.

```punk
describeList : List Str -> Str
describeList xs =
    case xs of
        [] ->
            "empty"

        [x] ->
            "only ${x}"

        [first, second, ..] ->
            "starts with ${first} and ${second}"


splitFirst : List a -> Maybe (a, List a)
splitFirst xs =
    case xs of
        [] ->
            Nothing

        [first, ..rest] ->
            Just (first, rest)
```

Destructure a tuple, record or tag directly in a parameter. Put a tag with
arguments in parentheses.

```punk
addPair : (Int, Int) -> Int
addPair (a, b) =
    a + b


addFields : { x : Int, y : Int } -> Int
addFields { x, y } =
    x + y


type Circle
    = Circle Float


radius : Circle -> Float
radius (Circle r) =
    r
```

Add an `if` guard when matching the pattern alone is insufficient.

```punk
describeResult : Result Int _ -> Str
describeResult result =
    case result of
        Ok n if n > 0 ->
            "positive"

        Ok _ ->
            "not positive"

        Err (BadLine line) ->
            line

        Err _ ->
            "other error"
```

### Errors with `try`

`try` before a call that returns a `Result` unwraps an `Ok`, or returns the
`Err` from the enclosing function at once:

```punk
parseLine : Str -> Result (I64, I64) _
parseLine line =
    case String.split "," line of
        [a, b] ->
            Ok (try number a, try number b)

        _ ->
            Err (BadLine line)


number : Str -> Result I64 _
number text =
    I64.fromStr text |> Result.fromMaybe (NotANumber text)


parseAll : Str -> Result (List (I64, I64)) _
parseAll text =
    pairs =
        text
            |> String.lines
            |> try List.mapTry parseLine

    Ok pairs
```

In a pipeline, `try` checks the result of that step. `try` takes one call
(`try f a b`); for more use parentheses:
`try (s |> String.trim |> parse)`. There is no postfix `?`.

`try` takes a `Result` only. For a `Maybe`, first say what went wrong when
there is nothing, as `number` does above. In a function that returns a
`Maybe` itself, use `Maybe.andThen` or `case`.

### Loops: `fold`

Use `List.map`, `List.filter`, recursion, or `fold` to work through a list.

The inline form takes a function. It can also receive the list from a pipeline.

```punk
sum xs =
    fold xs into 0 with fn x total = total + x


sumFromPipe xs =
    xs |> fold into 0 with add
```

In the block form, the body returns the new accumulator value. With several
accumulators, return a record of the fields that change. The fold returns a
record of all the accumulators.

```punk
sumFromBlock xs =
    fold x in xs into total = 0
        total + x


positiveStats xs =
    fold x in xs into count = 0, sum = 0
        if x > 0 then
            { count = count + 1, sum = sum + x }

        else
            {}
```

### Effects

A name ending in `!` does something (prints, reads a file). Call effects only
from other `!` functions; `main!` is the start. Each effect is one line in a
block:

```punk
main! _ =
    text =
        Stdin.readAll! ()

    Stdout.line! "read ${String.fromInt (String.length text)} characters"
```

### Tests

```punk
expect add 1 2 == 3
```

Top-level `expect`s run with `punk test`. `crash` and `dbg` are only allowed
inside an `expect` (rules P101, P102).

### Modules

```punk
module Grid exposing (Grid, at, Cell(..)) -- (..) exposes the tags too

import Grid exposing (Grid, at) -- in another file: Grid.punk, beside the main module
import Grid -- then use Grid.at
```

A module may expose a name it imports: `module Main exposing (Model, main)`
with `import Model exposing (Model)` passes `Model` on, so the main module
can keep only `main` and import the rest. A type passed on this way is an
alias of the other module's type; its tags stay that module's
(`Model.Loading`).

Imports follow Elm. A module with a dotted name is called by its whole
name, or by the name after `as`:

```punk
import Platform.Element -- then Platform.Element.text
import Platform.Element as Element -- then Element.text
import Json.Decode as D -- then D.string
import Platform.Http as Http exposing [Request, Response]
```

Write the `as` for every import you call by its last part. Without it,
`Element.text` is the error `P602`. `punk fix` adds the missing `as` to
every import of the app.

A module of your own can be in a folder too, and is named after it from the
folder of the main module: `src/Api/Price.punk` starts with
`module Api.Price exposing (...)`, and every module imports it as
`import Api.Price as Price`, also one in `src/Api/` itself. A library does
the same from its `source-dir`. A module can't give an import its own last
name: `Shop.Price` writes `import Api.Price as ApiPrice` (P705).

Everything a module exposes needs a type annotation (rule P201).

Every module of an app sees the platform and packages of its `punk.toml`:
the main module, and every module in the main module's folder or a folder
below it. So a sibling imports `Platform.Element`, `Platform.Command` or
`Platform.Db` as the app does, and calls them the same way (Elm order,
`Font.bold` without `()`). Only the main module exposes what the platform
wants (`Model`, `Msg`, `main`, or `Settings`, `main`). `punk check` on any
module of the app checks the whole app, in the app's context:
`punk check src/View.punk` checks `src/Main.punk` and every module it
imports, and reports the problems of each with its own file.

```punk
module View exposing (entryLine)

import Platform.Element as Element
import Platform.Font as Font
import Catalog exposing (Entry)

entryLine : Bool -> Entry -> Element msg
entryLine marked e =
    Element.row [Element.width Element.fill]
        [ Element.el [Font.bold] (Element.text e.name) ]
```

### Packages

Create a library with `punk new package my-library`. Its `punk.toml` says
where the modules live, which are public, and what the package depends on.
Use paths relative to `punk.toml` or HTTPS bundle URLs for dependencies.

```toml
[package]
name = "my-library"
source-dir = "src"
exposes = ["Greeting"]

[packages]
Json = "https://github.com/eelcoh/punk-json/releases/download/v1.0.1/DQSEZZ6t2eVy89jGr1A22VhMRUBcuzpjvVTM1ryboZnA.tar.zst"
```

Apps get `Json` automatically without listing it. Packages that need JSON
depend on [`eelcoh/punk-json`](https://github.com/eelcoh/punk-json) by its
release URL (built from `packages/json/` using the `punk new package` release
workflow; `packages/json/published.txt` pins it and a weekly workflow checks
for drift).

`punk check --schema punk.toml` generates `src/main.roc` next to the
modules. Its paths are relative to that header. The compiler checks that
the header matches `punk.toml` (P502). Packages that omit `source-dir`
put their modules and header next to `punk.toml`. Run
`punk test test/PackageTest.punk` to test the package through its header.
`punk test` in an app runs the `expect`s of the app, not those of the
packages it uses.

A single-file app beside the `my-library/` checkout can declare the package
with a path relative to the app file.

```punk
app [main!] { Platform: platform "cli", Library: "my-library/src/main.roc" }

import Library.Greeting as Greeting
```

For an app with a `punk.toml` at the same level, use
`Library = "my-library/src/main.roc"` under `[packages]`. Either form can
use the bundle's URL.

### Workspaces

Apps that share code are members of one workspace
([ADR 0032](https://github.com/eelcoh/punk/blob/main/docs/adr/0032-workspaces.md)).
`punk new workspace pool` makes `apps/server`, `apps/browser` and
`libs/contract`. The root `punk.toml` has only this table:

```toml
[workspace]
punk = "v0.1.13"                            # the exact release, for all members
members = ["apps/server", "apps/browser"]   # the apps
```

Each folder in `libs/` whose `punk.toml` has a `[package]` is a member by
itself, and the name of the folder is the name of the package. An app or
another library uses it by that name:

```toml
[packages]
Contract = "contract"      # libs/contract: import Contract.Prediction as Prediction
```

- A library lists `Json = "json"` itself when it needs it. It has no
  `Platform` imports and no `[capabilities]` (P805), and no `main.roc` to
  write or commit.
- Put the types that apps send each other in a library with their encoder
  and decoder, and test a round trip, a fixed JSON text and wrong input.
  Rows of the database and the model of a page stay in their app.
- At the root, `punk check`, `build`, `test`, `fmt` and `fix` go through
  every member in the order of `members`, the libraries before the apps that
  use them, and fail when one fails. A line `── apps/server` comes before
  what a member says, and an app is skipped when its library doesn't
  compile. In the folder of a member they do that member. `punk run` and
  `punk check --json` are for one app: use them in its folder.
- `punk build` checks a library, and makes no program for it. For a server
  or tui app the root's `punk test` runs the `expect`s as well as the tests
  of its host. The tests of an app include the `expect`s of the libraries it
  uses.
- `.punk/capabilities.json` records a library as `{ "path":
  "libs/contract", "sha256": "..." }`, the hash of its `punk.toml` and
  sources. After a change in `libs/`, `punk check` and `punk build` stop
  with P806 until `punk check --schema` has written the new one, so the
  change shows in the review of each server that uses it. At the root
  `punk check --schema` does this for every app that keeps a record.

For a mixed Rust repository, a server or tui member can set
`[app] host = "ui-host"` to select `rust/ui-host/Cargo.toml` in its workspace.
A host value containing `/` resolves from the member manifest, such as
`"../../rust/ui-host"`. Symlinks are resolved before checking that the crate
stays inside the workspace (P801). A bad explicit host never falls back to
the generated host and grants no capabilities. Without `host`, `.punk/host`
and the legacy lookup work as before. `punk build` passes `PUNK_APP_DIR`,
`PUNK_ENTRY` and `PUNK_CAPABILITIES` to the host build independently of its
Cargo directory. For direct Cargo builds of a host using the current
generated build script, set `PUNK_APP_DIR` to the member root; the enclosing
workspace's release pin is checked there too. A Cargo-wide `PUNK_APP_DIR`
selects one member; use `punk build` for other members. Keep build scripts outside
`rust/apps/`; see the workspace skill for a Cargo configuration example.

## Differences from Elm

| Elm | punk |
|-----|------|
| `\x -> x + 1` | `fn x = x + 1`, several parameters `fn a b = ...` |
| `let a = 1 in a + 2` | a block: `a = 1` on one line, `a + 2` on the next |
| `String` type | `Str` (the module is still `String`: `String.split`) |
| `String.length`, `slice`, `left`, `right`, `dropLeft`, `dropRight`, `indexes` count UTF-16 units | they count Unicode code points: `String.length "👋"` is 1 (2 in Elm), `String.length "café"` is 4 |
| `String.toList`, `String.uncons` give `Char`s | punk has no `Char`: a character is a one-code-point `Str`, so `String.toList "ab"` is `["a", "b"]` and `String.uncons` gives `Maybe (Str, Str)` |
| `String.lines` | same: splits on `\n`, `\r\n` and `\r` |
| `Int` is JS-sized | `Int` is 64-bit; `List.len`, `List.get`, `List.countIf`, `Dict.len` use `U64` (convert with `toInt` / `fromInt`) |
| `x // 0 == 0` | `//`, `%`, `modBy`, `remainderBy` trap on a zero divisor, and `I64.lowest // -1` traps too (`I64.lowest % -1 == 0`); use `Int.checkedDiv` / `Int.checkedRem` for `Result` |
| `"a" ++ String.fromInt n` | works, but `"a${String.fromInt n}"` is the usual way |
| `Debug.log` | `dbg`, only inside `expect` |
| `case` on `x :: xs` | list patterns `[x, ..xs]`; `::` does not exist |
| `(+)`, `(::)` | write a lambda: `fn a b = a + b` |
| `Html`, `Browser` | use the CLI, server or TUI platforms for app APIs. The browser counter exercises the Wasm host as a spike. See [ADR 0007](https://github.com/eelcoh/punk/blob/main/docs/adr/0007-browser-webassembly.md). |
| `Cmd`, `Sub`, `Browser.element` | the tui platform: `init`, `update`, `view`, `subscriptions`, `Cmd` and `Sub` (see "The tui platform") |
| `port`, `Task` | effects are `!` functions |
| `Time.here` gives the current offset only | `Time.here` gives the zone's offsets 1970-2100 with its summer time, so `toHour zone t` is right for a `t` in winter seen in summer; needs `clock = true` |
| `type alias Model = {...}` | same |
| `/=` | same (`!=` works too; write `/=`) |
| `compare "a" "b"`, `"a" < "b"` | `String.compare "a" "b"` (`compare`, `<`, `>`, `min`, `max` take numbers and custom types whose module exposes `compare : T -> T -> Order`; `String.compare` uses UTF-8 byte order — not locale collation: `"é"` sorts after `"z"`, uppercase before lowercase) |
| a module per file, `exposing` | same; the file name is the module name |

## Differences from Roc

If you know Roc, use this table to translate familiar constructs into punk.
Write punk syntax and use the interfaces documented here:

| Roc | punk |
|-----|------|
| `\|a, b\| a + b` | `fn a b = a + b` |
| `f(a, b)` | `f a b` |
| `List.map(xs, f)`, `xs.map(f)` | `List.map f xs`, `xs \|> List.map f` |
| `match x { A => 1, B => 2 }` | `case x of` with `A -> 1` lines |
| `if c { a } else { b }` | `if c then a else b` |
| `x?` | `try x` |
| `x ?? default` | `x \|> Maybe.withDefault default` (`Result.withDefault` for a `Result`) |
| `List.get`, `List.first`, `List.find_first`, `Dict.get`, `Str.split_first`, `U64.from_str`, ... return a `Try` | they return a `Maybe`; `Dict.update` takes a function from `Maybe v` to `Maybe v`, and `List.filterMap` one that returns a `Maybe` (`List.keepOks` one that returns a `Result`) |
| `List.keep_if`, snake_case | `List.filter` (Elm name) or `List.keepIf`; camelCase everywhere |
| `List.walk(xs, 0, \|s, x\| ...)` | `List.foldl (fn x s = ...) 0 xs`: the state comes last in the lambda |
| `Shape := [Circle(F64)]` | `type Shape = Circle F64` |
| `# comment` | `-- comment` |
| `var`, `for`, `while`, `return` | `fold`, recursion, `List.*` |

Roc functions without an Elm name exist too, in camelCase, with the value
they work on last: `Str.splitOn "," text`, `List.dropIf`, `U64.toStr n`.
Number functions keep Roc's order: `U64.toStr n`, `U64.fromStr s`,
`I64.toStr n`, `F64.toStr x`, `U64.absDiff a b`, `F64.sqrt x`.

## Errors

`punk check --json` writes one JSON document:

```json
{
  "file": "app.punk",
  "errors": 1,
  "warnings": 0,
  "problems": [
    {
      "severity": "error",
      "code": "P708",
      "title": "Syntax Error",
      "file": "app.punk",
      "line": 7, "column": 34, "endLine": 7, "endColumn": 35,
      "message": "There is a syntax error in app.punk.\n\nP708: 'notDefined' is not defined: ...",
      "fix": null
    }
  ],
  "arithmetic": {
    "version": 1,
    "complete": true,
    "counts": { "unproven": 1, "provenSafe": 0, "checked": 0 },
    "limitation": "This is about the code of these modules. ...",
    "modules": [{ "file": "app.punk", "module": null, "mode": "report", "incomplete": null }],
    "exclusions": [{ "kind": "platform", "name": "Platform" }],
    "owners": [
      {
        "file": "app.punk", "name": "total", "kind": "function",
        "operations": [
          { "operation": "add", "symbol": "+", "numericType": "I64", "state": "unproven", "risks": ["overflow"], "reason": "its operands are not constants", "line": 5, "column": 14, "endLine": 5, "endColumn": 15 }
        ]
      }
    ]
  }
}
```

`arithmetic` is a report, not a list of problems (see "Strict arithmetic"):
fix something there only when the task asks for it, or when `P107` is in
`problems`. `complete` is false when an error in a module can hide operations.

Positions are 1-based and in the `.punk` file. Each error is a problem of
its own, with its own `fix`: punk checks every top-level definition, also
after an error in one before it, so one run lists all of them. Errors in
the header, the imports or a `table` stop the file at the first. Roc's type
errors come once punk finds none (as in Elm, first the names, then the
types), and then for every definition too. A syntax error the parser finds
(a missing `=`, `crash` outside a test) stops the file. `code` is stable:

| Code | Meaning |
|------|---------|
| `P001` | punk syntax error (the message says what was expected) |
| `P101` | `crash` outside an `expect`: return a `Result` or `Maybe` instead |
| `P102` | `dbg` outside an `expect` |
| `P103` | an import of a `.roc` file next to the program: the program's modules are `.punk` files; Roc code comes in as a package |
| `P104` | `expect!` outside the app module of a server app: test pure functions with `expect` |
| `P105` | `Secret.fromText` outside an `expect` or `expect!` test: read secrets from settings (`Config.secret`) |
| `P106` | a module defines `isEq` or `toHash`: equality and hashing are structural; keep the constructor private and normalize in a constructor function instead |
| `P107` | arithmetic that can fail in a module that `[arithmetic]` in `punk.toml` makes strict: use the checked function the message names and handle its `Result` (see "Strict arithmetic") |
| `P201` | an exposed value of a module has no type annotation |
| `P301` | the SQL of `Sql.query` is not a string literal: pass values as parameters (`$1`) |
| `P303` | the SQL of `Sql.query` names a table the module doesn't declare or a column it doesn't have, gives a parameter of another type than its column (`hits > $1` wants `Sql.int`), or the list doesn't have `$1` up to the last parameter; or the SQL changes settings or the role (`SET`, `RESET`, `set_config`, `DO`, `'punk.user_id'`) |
| `P302` | a Mongo collection or field name (`Mongo.collection`, `Filter.*`, `Update.*`, `Mongo.sortBy`, `Mongo.lookup`, `Mongo.group`, `Mongo.sum`, ...) is not a string literal, or is empty or starts with `$` |
| `P304` | `Mongo.index`/`Mongo.unique`/`Mongo.validate` outside the declaration of a collection at the top of a module, the same collection declared in two modules (the error names both), a field list that isn't literal names, a decoder punk can't read for a validator, or indexes and validators that differ from the app's `mongo.json`: run `punk check --schema` |
| `P401` | a `table` declaration: its row type is not a record of storable columns, its key is not a column, a policy line is missing, or two tables have one name in the database (`matchResults` and `match_results`) |
| `P402` | a query that can't run in the database: not a pipeline from a table to `Db.all`/`first`/`update`/`delete`, or a function the database can't run |
| `P403` | a query uses a column the table doesn't have, or a value of the wrong type |
| `P404` | a query does what the table's policy forbids (`delete nobody`), or `Db.runAs!` where no policy looks at the user |
| `P405` | the tables differ from `schema.sql`: run `punk check --schema`, with a `migrate` when rows change; or a `migrate` that is done |
| `P501` | the code does what the app's `punk.toml` doesn't allow (the clock, randomness, the log, the key-value store, files, a Postgres table or operation, a Mongo collection). Don't widen `punk.toml` on your own: say which line the feature needs, a person reviews it |
| `P502` | `punk.toml` has a table, key or value punk doesn't know; or the app it names has an `app` header, or a module header that doesn't list what it exposes; or a library's `main.roc` is not what its `[package]` says (run `punk check --schema punk.toml`) |
| `P503` | a `server` app with an inline `app [...]` header has no `punk.toml` next to it (ADR 0012): apply the fix to create a minimal zero-capability `punk.toml`, or run `punk check --schema <file>` |
| `P504` | a Postgres query needs an IR entry in `.punk/capabilities.json`. Run `punk check --schema` on the app's entry file |
| `P505` | there is a `capabilities.json` in both places: `.punk/capabilities.json` and the old one next to the app. Delete the old one (or run `punk check --schema`) |
| `P506` | the compiler could not render the app's Postgres queries. Check the installed renderer and run `punk review --queries` to inspect the manifest |
| `P507` | an explicit app route collides with a host probe path: rename the route, or set a different `[server] liveness` or `readiness` path in `punk.toml` |
| `P508` | app code calls an internal platform building block (`Cmd.fetch`, `Cmd.ask`, `Cmd.zone`, `Cmd.page`, `Cmd.work`, `Sub.every`, `Sub.onFragment`, `Sub.onResize`, `Mongo.runFind!`) directly: use the platform module that wraps it (`Http`, `Storage`, `Time.here`, `Nav`, `Viewport`, `Command`, `Clock.every`, `Mongo.all!`/`first!`) |
| `P601` | the module imports the tui platform's `View`, which was removed in v0.1.11. Write the view as an `Element msg` with `Platform.Element`; the message says what each `View` function becomes |
| `P602` | the file calls an import by its last part (`Element.text`) without `as`. Write `import Platform.Element as Element`; the fix does it, and `punk fix` does it for the whole app |
| `P603` | a warning: `capabilities.json` is in its old place next to the app. Run `punk check --schema`, which moves it to `.punk/capabilities.json`; the old place stops working in the next release |
| `P604` | code of before v0.1.13 takes a `Result` where a builtin now returns a `Maybe` (`List.get`, `Dict.get`, `U64.fromStr`, ...): match on `Just` and `Nothing`, use `Maybe.withDefault`, and before `try` name the error with `Result.fromMaybe` |
| `P701` | an import names no module: no `.punk` file of the program has that name, and no package or platform gives it. `Api.Price` is `Api/Price.punk` from the folder of the main module, in every module. Check the spelling and the folder |
| `P702` | a qualified name (`Catalog.entries`) that its module doesn't define, also of a builtin module (`U64.toText`: Roc's builtins have no such name), or of a module that isn't imported (`Stderr.line!` without `import Platform.Stderr as Stderr`; the fix adds the import) |
| `P703` | a qualified name, or a name in `exposing`, that its module doesn't expose: add it to that module's `exposing` list (`Shape(..)` for the tags) |
| `P704` | an unqualified name (a value or a type) has two meanings: two imports expose it, or an import exposes a name the module defines itself. Take it out of one `exposing` list and qualify it there |
| `P705` | two imports bind the same name, or an import binds the last name of the module itself: give it another `as` alias |
| `P707` | the imports go round in a circle (A imports B, which imports A): move what both need into a module of its own |
| `P708` | a lowercase name without a module in front is not defined: not a local name, not at the top of the module, not in an import's `exposing` list, and not one of Elm's basics (`identity`, `max`, `toInt`). Often a typo: when exactly one name in scope is close, the fix changes it. Tags are not checked (Roc has structural tags), and neither is a module with an import that exposes everything (`exposing (..)`) |
| `P709` | a local name hides a top-level name or an exposed import (shadowing): rename the local one; the fix does it |
| `P710` | a definition, parameter or other local name starts with `punk_`: those names are reserved for the compiler. Pick another name; a record field may have it |
| `P801` | workspace layout or membership error (missing, duplicate, nested or escaping member, nested workspace, bundled-name collision in `libs/`, root manifest with extra tables, or member not having exactly one of `[app]` and `[package]`) |
| `P802` | `[workspace].punk` is missing or not an exact release pin, a member overrides it, or the compiler version does not match it |
| `P803` | workspace dependency error (unknown bare name, relative path outside workspace or not targeting a package member, standalone path edge into a workspace member, or dependency on an app) |
| `P804` | dependency cycle between workspace members: break the cycle by moving shared code into a library both depend on |
| `P805` | workspace library purity error: a library under `libs/` has platform imports, grants/capabilities or an `app` entry point, directly or transitively |
| `P806` | the committed `.punk/capabilities.json` of a workspace app is missing or is from before a change in its code or in a library it uses. Run `punk check --schema` in the app or at the root, and commit the change |
| `roc/<title>` | a problem the type checker found, such as `roc/type-mismatch`, `roc/name-not-in-scope`, `roc/missing-method` |

`fix` is null, or a change that fixes the problem when there is exactly one
obvious one. Apply it as it is, then check again:

```json
"fix": {
  "title": "Write '=' instead of ':'",
  "edits": [
    { "file": "app.punk", "line": 9, "column": 9, "endLine": 9, "endColumn": 10,
      "oldText": ":", "newText": "=" }
  ]
}
```

Each edit replaces `oldText` (from `line`:`column` up to just before
`endLine`:`endColumn`, columns in bytes) with `newText`; an empty `oldText`
is an insertion, and an edit at `1:1` with empty `oldText` targeting a
non-existent `file` creates that file. Apply the edits of one fix from the
last to the first. A fix can move the lines below it, so after one fix check
again before using the places of the other problems. Fixes there are now: `:`
instead of `=` in a record, `return`, a `?` after a call (`try` goes in
front), `->` or commas in an Elm-style `fn`, a misspelt column of a table
(P403), `Maybe.map` and `Maybe.andThen` on a column of a `leftJoin`, a
missing `punk.toml` on a `server` app (P503, creating a zero-capability
manifest), a misspelt name (P708, or `roc/name-not-in-scope` in a module
with an `exposing (..)` import, when exactly one name is close), a missing `import Platform.X as X` (`roc/does-not-exist`),
the `as` of an import called by its last part (P602), and the new name of a
local that hides a top-level one (P709).

A fix with `"machineApplicable": true` keeps what the program does and is
the one change its rule asks for (now P602 and P709). `punk fix`
applies all of those in the app, check by check, and formats the files it
changed. Look at the other fixes before you apply them: a close name is a
guess.

Warnings (`severity: "warning"`) do not stop the program: it builds and
runs. `punk check` exits with 2 on warnings alone; `punk check --json` exits
with 0 and counts them in `warnings`. A warning
`roc/unconditional-condition` on `main!` for a value known at compile time
(such as an example input in the file) is harmless.

Some type-checker messages mention Roc syntax (`.toStr()`, `List.len`): read
them as the punk spelling (`String.fromInt`, `List.length`).

"Roc hit an internal compiler error" is a bug in the Roc compiler, not in
your code. `punk check` then still reports the type errors, on stdout with
`--json` too, and names the crash on stderr: fix the errors first. When
there are none, `punk check` passes with a note, but `punk run` and `punk
test` can crash. With "Boxy lowering invariant violated" the cause is often a
top-level constant with a type variable, such as `plain : Attribute msg`
used in another module (#615), or a decoder (#439). Make it a function:
`plain : {} -> Attribute msg`, defined as `plain _ = ...` and used as
`Look.plain {}`.

A link error naming `undefined symbol: roc_*` or `undefined reference to 'roc_*'`
when building a server or terminal app means `.punk/host` (or a pinned
`punk-server` / `punk-tui` crate) is older than the compiler and lacks a hosted
function the platform calls. Make a new app of the same kind with this punk
(`punk new ...`), put its `.punk/host` in place of yours (keeping local edits
such as `SETTINGS`), or bump the pinned host crate.

## punk.toml: what the app may do

Next to an app, `punk.toml` says what it may do. The compiler checks every
module against it (P501): a call of `Clock.now!` needs `clock = true`, a
`Db.delete` on `notes` needs `"delete"` in `notes = [...]`.

```toml
[app]
platform = "server"   # the platform, as in an app header
name = "notes"        # default: the project folder's name
main = "src/Main.punk" # default; the module that exposes what the platform wants

[packages]                       # by the name the app imports them with
Tokens = "https://github.com/eelcoh/punk-jwt/releases/download/v0.2.1/Fo8bFepkT2BEKwgmU6GNALxwdbRWZcJVD9zuP8JUxTE6.tar.zst"

[capabilities]        # only what is on: anything not listed is denied
clock = true          # Clock, Time.now!, Time.here, Uuid.generate!
random = true         # Random, Uuid.generate!
log = true            # Log
kv = true             # Kv
files = "read"        # "read" (File.read!, File.read, File.list) or "write"

[tui.commands]                   # tui apps only: host commands (Command)
"books.copy" = { progress = true, serial = true }

[capabilities.postgres]          # Db.run!, Sql.query, Postgres
notes = ["read", "insert", "delete"]  # a table as the program names it

[capabilities.mongo]             # Mongo
collections = ["links"]

[limits]
memory = "128Mi"        # whole-process budget for the deployment
request-memory = "32Mi" # live Roc allocations for one request
request-timeout = "5s"  # incoming request deadline (default 30s)
request-body = "1Mi"    # maximum HTTP request body

[arithmetic]            # see "Strict arithmetic"
strict-modules = ["Invoice"]
```

`punk check --schema app.punk` writes `.punk/capabilities.json` in the
project (commit it): what the program uses now, per capability by module.
A table is there by its name in the database, as in `schema.sql`: `table
matchResults` is `match_results`.
`punk check --uses [--json]` prints the place (file, line, column) of each
use. A `capabilities.json` next to the app is the old place: `punk check`
warns (P603), it is an error when both exist (P505), and `--schema` moves
it. Without a `punk.toml` it writes one
with exactly that; with one, it warns about what it allows and the app
doesn't use. Treat `punk.toml` as the person's: when a feature needs more,
name the line it needs in your answer, and leave the change to be reviewed.

A server may declare `[telemetry] otlp = true`. `punk check --schema` records
`"telemetry": "otlp"` at the top level of `.punk/capabilities.json`, and
`punk review` reports it as deployment-configured outbound egress. It grants
no app HTTP capability; do not put endpoints or credentials in `punk.toml`.
Absent or false means no declaration. With a current generated host,
`punk run`/`build`/`test`, container builds and `unikernel.sh` select the host
feature automatically. Set `OTEL_EXPORTER_OTLP_ENDPOINT` in the deployment;
missing/empty means no exporter. Public collectors require HTTPS; a private
collector also needs `OTEL_ALLOW_PRIVATE_ENDPOINT=true`. Authentication uses
`OTEL_EXPORTER_OTLP_HEADERS` (the secret channel on Hermit, never boot args).
Keep all host `OTEL_*` names out of application `SETTINGS`, even when disabled.
The host adds request spans, RED metrics and correlated log IDs without app
code. Probes are excluded, routes are `UNMATCHED`, and raw paths/bodies/secrets
must stay out of app logs too. Postgres and Mongo calls produce request child
spans, including inside transactions. Postgres adds the operation and
`punk.query.id`, never SQL or parameter values. Mongo adds only fixed operation
labels, never collection names, filters, documents or values. Outbound HTTP
calls add child spans with a fixed method, an allowed origin host/port, actual
response status when available and fixed failure categories; no URL paths,
queries, bodies, headers, credentials or error messages. Their fresh host-owned
`traceparent` reaches the peer only under an active typed request. The host now
silently drops an app's own plain `traceparent`/`tracestate`/`baggage` headers
and refuses them as secret headers, including with export disabled, so app code
cannot forward baggage or override host context.
Hosted `Secret.verifyHmacSha256!` counts accepted/rejected outcomes in
`punk.secret.verifications`, without secret spans, names or values. Pure
comparisons with `Secret.matches`, signing and secret reads are not counted.
Backend-wide Postgres/Mongo checkouts populate `punk.db.pool_wait_ms` with only
the fixed backend label. Durations include waiting/connecting and failed
attempts, including startup/probe checkouts, but exclude query execution. No
pool identities, addresses, connection strings or query data enter the metric.
Remaining telemetry acceptance work follows in #331.

The generated report includes `[limits]`. The server can reduce ambit's
1 MiB body limit with `request-body`, answering 413 before it calls the
handler. An integer overflow, Roc trap, or breach of `request-memory`
ends the request with 500 and frees its remaining Roc allocations.
[ADR 0009](https://github.com/eelcoh/punk/blob/main/docs/adr/0009-request-isolation.md)

`request-timeout` (default 30 s, must be greater than zero) bounds incoming
request handling across Postgres, Mongo, outbound HTTP (which also caps each
call at half of `request-timeout`, between 1 ms and 10 s), and allocating Roc
loops; a request cut off at its deadline answers 504, frees its allocations,
and rolls back open transactions.
[ADR 0010](https://github.com/eelcoh/punk/blob/main/docs/adr/0010-incoming-request-timeout.md)
The deployment is responsible for enforcing `memory` across the whole process
or VM.

## The platform

`cli` (`app [main!] { Platform: platform "cli" }`) provides:

```punk
Stdout.line! : Str => {} -- prints a line
Stdout.write! : Str => {} -- prints without a newline
Stderr.line! : Str => {}
Stdin.line! : () => Str -- one line, "" at the end of the input
Stdin.readAll! : () => Str
File.read! : Str => Result Str [FileErr Str]
File.write! : Str -> Str => Result {} [FileErr Str] -- path, text
Env.get! : Str => Maybe Str -- "GREETING" reads PUNK_ENV_GREETING
Clock.now! : () => I64 -- milliseconds since 1970 (Elm's posixToMillis)
Clock.elapsed! : () => I64 -- milliseconds since the program started
Random.u64! : () => U64 -- 64 random bits from the OS
```

`File.read!` and `File.write!` only work on files named on the command line
(`punk app.punk input.txt`); any other path gives `Err (FileErr msg)`. Take
the path from the arguments passed to `main!`.

Run a CLI project with `PUNK_ENV_GREETING=Hello punk run -- Ada` to give it
the argument `"Ada"` and the setting `GREETING`. With
`import Platform.Env`, `Env.get! "GREETING"` returns `Just "Hello"`, or
`Nothing` if it is unset. The `PUNK_ENV_` prefix marks variables that
the app can read. A built executable receives the same inputs directly,
as in `PUNK_ENV_GREETING=Hello ./build/hello Ada`.

`main! : List Str => {}` takes the raw arguments after the program name.
`punk run -- --name Ada` passes `["--name", "Ada"]`, and the app can parse
that list with a pure function. Use `main! _ = …` to ignore the arguments.

Import what you use: `import Platform.Stdout`, `import Platform.File`, ...

A package name may be capitalized, as modules are: `{ Platform: platform
"...", Json: "..." }` with `import Platform.Stdout` and `import Json.Decode
as D`. All examples use it; lowercase `pf` and `json` keep working.

### The server platform

`platforms/server` is for HTTP servers (on ambit's server platform). The app
is a decoder for its settings and one function, called for every request
with the settings and the request. This example uses `platform = "server"`
under `[app]` in `punk.toml`, with the app in `src/Main.punk`.

```punk
module Main exposing (Settings, main)

import Platform.Http as Http exposing [Request, Response]
import Platform.Config as Config


main =
    { settings = settings, handle! = handle! }


-- What the app needs from the server's settings; `Config.succeed {}` for none.
type alias Settings =
    { greeting : Str
    }


settings : Config.Decoder Settings
settings =
    Config.map (fn greeting = { greeting = greeting })
        (Config.text "GREETING" |> Config.withDefault "hello")


handle! : Settings -> Request => Response
handle! config req =
    case toRoute req of
        Just Hello ->
            { status = 200, headers = [], body = Str.toUtf8 "${config.greeting}\n" }

        Just (Greet name) ->
            { status = 200, headers = [], body = Str.toUtf8 "${config.greeting} ${name}\n" }

        Nothing ->
            { status = 404, headers = [], body = [] }


-- The app's own type: one tag per route.
type Route
    = Hello
    | Greet Str


toRoute : Request -> Maybe Route
toRoute req =
    case (Http.method req, Http.segments req) of
        (Get, ["hello"]) ->
            Just Hello

        (Get, ["hello", name]) ->
            Just (Greet name)

        _ ->
            Nothing


expect toRoute (Http.request Get "/hello/ann") == Just (Greet "ann")
```

The host reserves `/livez` and `/readyz` before this router. They return
empty 200 or 503 responses. Liveness stays 200 during startup; readiness is
503 until settings, secrets, migrations and every declared database are
ready, then tracks database availability with a shared one-second cache.
App paths return an empty 503 during startup, and startup failures still
exit the process. Configure different paths with `[server] liveness =
"/health/live"` and `readiness = "/health/ready"` in `punk.toml`, then run
`punk check --schema` and rebuild. P507 rejects explicit literal route
collisions in app modules. Dynamic routing and catch-all branches are
allowed but never see the reserved paths, on containers or Hermit. On Cloud
Run, use `/readyz` as the startup probe and `/livez` as the liveness probe.
`PORT` is read by the host wiring (`SETTINGS` must list `"PORT"` if app code
reads `Config.int "PORT"`), Postgres supports both TLS (`sslmode=verify-full`
with `DATABASE_CA`) and Cloud SQL Unix sockets (`Grant::UnixSocket`), and
native servers drain in-flight requests on `SIGTERM` (8 s default deadline).
Current generated native hosts accept `LOG_FORMAT=json` for Cloud Logging:
stdout is JSON lines with `severity`, `message` and RFC 3339 `time`, including
startup and Lockdown warnings. Plain text stays the default (`LOG_FORMAT=plain`)
and has no ANSI when stdout is not a terminal; `NO_COLOR` also disables color.
Keep `LOG_FORMAT` out of app `SETTINGS`. Both formats retain `Log` sanitization
and secret redaction. With OTel enabled, existing typed trace/span IDs populate
Cloud Logging's trace fields; outside those spans they are omitted. No raw
path becomes a route field. Older generated hosts need refreshed wiring.

Route with a `case` on `(Http.method req, Http.segments req)` into a
`type Route` of the app's own, not on the text of `req.path`: the `case` in
`handle!` then has to cover every route, and `toRoute` is a pure function
to test with `expect`.

```punk
Request : { method : Str, path : Str, query : Str, headers : List (Str, Str), body : List U8 }
Response : { status : U16, headers : List (Str, Str), body : List U8 }
Http.method : Request -> Http.Method -- Get | Head | Post | Put | Patch | Delete | Options | Other Str
Http.segments : Request -> List Str -- "/notes/n1/" is ["notes", "n1"], each part percent-decoded
Http.header : Str -> Request -> Maybe Str -- a header, the name in any case: Http.header "authorization" req
Http.request : Http.Method -> Str -> Request -- a request to test a router on: Http.request Get "/notes?all=1"
Need.custom : (Request => Result a Response) -> Need a
Need.body : (Str -> Result a Str) -> Need a -- UTF-8 and parse errors become HTTP 400
Http.with! : Need a -> (a => Result Response e) -> Request => Result Response e
Http.with2! : Need a -> Need b -> (a -> b => Result Response e) -> Request => Result Response e
Http.with3! : Need a -> Need b -> Need c -> (a -> b -> c => Result Response e) -> Request => Result Response e
Http.recover! : (e => Response) -> (Request => Result Response e) -> Request => Response
Http.json : U16 -> Str -> Response -- already-encoded JSON
Http.problem : U16 -> Str -> Response -- RFC 9457 title and status
Http.noContent : Response
Kv.get! : Str => Result (Maybe Str) [KvErr Str]
Kv.put! : Str -> Str => Result {} [KvErr Str] -- key, value
Kv.delete! : Str => Result {} [KvErr Str]
Clock.now! : () => I64 -- milliseconds since 1970
Time.now! : () => Posix -- import Platform.Time exposing [Posix]
Time.posixToMillis : Posix -> Int -- also Time.millisToPosix : Int -> Posix
Time.toIso8601 : Posix -> Str -- "2026-11-24T12:14:20.123Z"
Time.fromIso8601 : Str -> Maybe Posix -- Z or an offset (+01:00); Nothing for anything else
Uuid.generate! : () => Uuid -- import Platform.Uuid; version 7, ids made later sort later
Uuid.toString : Uuid -> Str -- "019ab5c4-1e2f-7a3b-9c4d-5e6f7a8b9c0d"
Uuid.fromString : Str -> Maybe Uuid -- either case, with or without the dashes
Random.u64! : () => U64
Log.info! : Str => {} -- also Log.warn!, Log.error!
```

Header names in a request are lower case. `Http.with*` answers with the
first failed need's response. `Http.recover!` maps the handler's error.
Use `Decode.parse : Decoder a -> Str -> Result a Str` with `Need.body` to
decode JSON.

For a server project, use `punk run -- "Ada Lovelace"` to give the app
startup arguments. Include `Config.arguments` in the settings decoder.
The built executable accepts the same arguments directly.

Settings are text the wiring gives by name (environment variables it lists
in `SETTINGS` in `.punk/host/src/lib.rs`). The `settings` decoder types them;
the server runs it when it starts and refuses to start, naming every
setting that is missing or wrong. A password, key or token is a `Secret`,
never a `Str`: it can't become text, so it can't reach a log or a response.

```punk
Config.text : Str -> Config.Decoder Str -- the setting with this name: Config.text "BASE_URL"
Config.arguments : Config.Decoder (List Str) -- arguments in order, after the program name
Config.int : Str -> Config.Decoder Int -- "3600"
Config.bool : Str -> Config.Decoder Bool -- "true" or "false"
Config.secret : Str -> Config.Decoder Secret -- not empty; a message about it never shows it
Config.signingKey : Str -> Config.Decoder Secret -- an HMAC key: at least 32 bytes, checked at start
Config.withDefault : a -> Config.Decoder a -> Config.Decoder a -- when missing: Config.int "PORT" |> Config.withDefault 8080
Config.maybe : Config.Decoder a -> Config.Decoder (Maybe a)
Config.map : (a -> b) -> Config.Decoder a -> Config.Decoder b -- also map2 .. map6, as Json.Decode
Config.succeed : a -> Config.Decoder a -- also Config.fail : Str -> .., Config.andThen
Config.decode : Config.Decoder a -> List (Str, Str) -> Result a Str -- for tests: Config.decode settings [("BASE_URL", "x")]
Config.decodeWithArgs : Config.Decoder a -> List Str -> List (Str, Str) -> Result a Str
Secret.matches : Str -> Secret -> Bool -- constant time: Secret.matches token config.apiKey
Secret.verifyHmacSha256! : List U8 -> List U8 -> Secret => Bool -- input, MAC, key; HS256 JWTs via the jwt package
Secret.signHmacSha256! : List U8 -> Secret => List U8 -- input, key: the 32-byte MAC (empty for a key under 32 bytes); sign with Jwt.unsigned, Jwt.toSign, Jwt.signed (jwt v0.2.0)
Secret.fromText : Str -> Secret -- only in expect/expect! tests (P105); import Platform.Secret
```

#### Outbound HTTP with credentials

`HttpClient.HttpErr` carries a `code` and a `message`. Codes are
`not_allowed` (origin not granted or no client configured), `ssrf` (blocked
address), `invalid_request` (malformed URL, method or header), `timeout`
(deadline expired), `too_large` (response limit exceeded), and `network`
(DNS, TCP, TLS or HTTP protocol error). On Hermit, `busy` means all eight
outbound exchange slots shared by the application's client are still occupied.
A slow upstream occupies one slot until its kernel operation and socket cleanup
finish, even if the caller has timed out. OTLP export has a separate slot.

Import `Platform.HttpClient as HttpClient` in a server app and read the
credential with a named decoder such as `Config.secret "API_KEY"`. Pass
`HttpClient.secretHeader "Authorization" "Bearer " config.apiKey` in the
list given to `HttpClient.sendWithHeaders! headers request`.
`HttpClient.textHeader name value` adds a public field to the same list.

```toml
[capabilities.http]
allow = ["https://api.example.com"]

[capabilities.http.secret-origins]
API_KEY = ["https://api.example.com"]
```

Each credential destination is an exact HTTPS origin from the ordinary
allow-list. The host resolves the startup setting after authorizing
the origin. The prefix is public text. Use `Sim.httpReply!` for a test
reply and `Sim.hasSecretHeader! Get url "authorization"` to check the
field by name. `Sim.sentTo! Post url` gives the requests the app sent to
that exact URL in this test, oldest first, as `List HttpClient.Request`
(also those without a reply): compare them with the request a pure function
makes, or with `[]` when nothing may go out. A secret header is last in
`headers`, with an empty value. See [ADR 0005](https://github.com/eelcoh/punk/blob/main/docs/adr/0005-outbound-http-capability.md#amendment-for-secret-request-headers).

#### Tests with effects: `expect!` and simulations

A server app tests its API in punk itself, next to the code, never in Rust.
`expect! "name"` and an indented block is a test with effects: it sends
requests to the app with `Sim.request!` and checks the answers. Each one
runs once, on a database of its own (an empty schema, with the tables of
`schema.sql`), with the settings in the app's `testSettings`. `punk test`
runs them through `.punk/host/tests/punk.rs`. Use `PUNK_TEST_POSTGRES` for
Postgres and `PUNK_ONLY=<part of a name>` to select tests. A failure lists every check that failed, and the test goes on after
one. `expect!` is only for the app module of a server app (P104).

```punk
import Platform.Http as Http
import Platform.Sim as Sim


testSettings : List (Str, Str)
testSettings =
    [("BASE_URL", "https://s.test")]


expect! "a link can be read back"
    created =
        Sim.request!
            { method = "POST"
            , path = "/links"
            , query = ""
            , headers = []
            , body = Str.toUtf8 "https://a.example"
            }

    Sim.equal! 201 created.status
    shown =
        Sim.request! (Http.request Get "/abc")

    Sim.equal!
        ( 302
        , [("location", "https://a.example")]
        )
        (shown.status, shown.headers)


-- Rows from before a migration: start the database at that version.
expect! "old links get no owner"
    Sim.migrate! 2
    Sim.sql! "INSERT INTO links (id, url) VALUES ('abc', 'https://a.example')"
    Sim.equal! 302 (Sim.request! (Http.request Get "/abc")).status
```

`simulations` go further: a world the test controls (the clock, randomness
from a seed, outages, requests at the same time), each one run with 20
seeds. A failure names its seed, and `PUNK_SIM_SEED=<seed> punk test` runs
it again, exactly. Use them for time, outages and races; use `expect!` for
the rest.

```punk
import Platform.Sim as Sim exposing [Simulation]


simulations : List Simulation
simulations =
    [{ name = "a link expires", settings = testSettings, run! = expires! }]


expires! : () => {}
expires! () =
    created =
        Sim.request!
            { method = "POST"
            , path = "/links"
            , query = ""
            , headers = []
            , body = Str.toUtf8 "https://a.example"
            }

    Sim.equal! 201 created.status
    Sim.advance! 3600000
    Sim.equal! 410 (Sim.request! (Http.request Get "/abc")).status
```

```punk
Sim.request! : Request => Response -- the app answers it, as one from the network
Sim.together! : List Request => List Response -- at the same time: the seed picks who goes on at each effect (never inside a transaction)
Sim.advance! : I64 => {} -- the clock, in milliseconds (it starts at 2023-11-14 22:13:20 UTC)
Sim.down! : [KvStore, KvWrites, Database, Documents] => {} -- from now on it fails (Postgres: SQLSTATE 08006, Mongo: code 6)
Sim.up! : [KvStore, KvWrites, Database, Documents] => {}
Sim.equal! : a -> a => {} -- expected, actual; a failure is reported and the run goes on
Sim.check! : Str -> Bool => {} -- Sim.check! "three ids" (List.length ids == 3)
Sim.migrate! : I64 => {} -- the database at this version of schema.sql; the next request brings it to the last
Sim.sql! : Str => {} -- SQL as the owner of the tables, past their policies: rows from before, or of other users
Sim.signedToken! : Str -> Str => Str -- key, claims JSON: an HS256 JSON Web Token, for an app that checks tokens
Sim.seed! : () => U64
```

The body of a response is bytes: `Str.fromUtf8 response.body |> Result.withDefault ""`
gives the text to compare.

Each run gets a new app (with the test's settings), an empty
key-value store and, for Postgres, a schema of its own. Outside a simulation
`Sim` does nothing and its requests answer 500.

The app has no other way to reach
the world: no files, no network, no environment. It is not run with
`punk app.punk`: `punk build` makes an archive that a small Rust crate links
and tests (see `platforms/server/README.md` and `examples/shortener/`).
Annotate an effect with more arguments as `Settings -> Str => Result Response _`.

### Postgres: tables and queries

Declare a table in punk, with the type of its rows, its key and who may
read, insert, update and delete its rows (a table without all four doesn't
compile, P401). Queries are pipelines from the table. The compiler checks
the columns and their types and emits typed, parameterized query IR for
supported query shapes. The Postgres host renders that IR at startup.
Run `punk check --schema app.punk` after changing a query or a table.
It updates `capabilities.json` with the query IR and `schema.sql` with
the table versions the wiring applies in order.

`key group member` declares an ordered composite primary key. Every
component is non-optional `Uuid`, `Int`, `Str`, a nominal wrapper of one,
or a closed enum with no payloads. Enums store their exact constructor
names as text with a CHECK constraint, and decode to the same enum,
including imported types. Single-column scalar keys keep their existing
types. Duplicate, unknown, nullable or missing key components are P401.

Use `memberships |> Db.byKey { group, member } |> Db.first` for a complete
identity. The closed record contains exactly the key fields with their
declared types (P403); field order does not matter. `Db.byKey` applies once
to a declared base table, before joins, grouping or projection (P402).
Subsequent filters may narrow it. `Db.update` and `Db.delete` work after
it too; every key component is immutable, even when assigned its current
value. A partial lookup uses `Db.filter` and may match several rows.
Policies still control access: possessing a key record grants none.
See `examples/memberships` for two- and three-component keys.

Adding, removing, reordering or replacing key components, changing their
types or enum tag sets needs an explicit `migrate`, as for a single key.
The database rejects invalid existing rows atomically; the compiler does
not invent a data transition. Apps with composite keys use query IR v2,
ordered `postgres_keys` metadata and a server host from v0.1.13 or newer,
even without query sites. Regenerate the manifest and rebuild the host.
Mongo table pipelines and policies are postponed (P402); the separate
Mongo collection API has no table-policy semantics.

```punk
import Platform.Db as Db
import Platform.Time as Time exposing [Posix]
import Platform.Uuid as Uuid


type LinkId
    = LinkId Uuid


type alias Link =
    { id : LinkId
    , url : Str
    , created : Posix
    }


table links : Link
    key id
    read everyone
    insert everyone
    update nobody
    delete nobody


findLink : LinkId -> Db.Query (Maybe Link)
findLink id =
    links
        |> Db.filter (fn link = link.id == id)
        |> Db.first

-- in an effect: case try Db.run! (findLink id) of ...
-- a new one: Db.insert { id = LinkId (Uuid.generate! ()), url, created = Time.now! () } links
```

A column is a `Str`, `Int`, `Float`, `Bool`, `Posix` (`timestamptz`),
`Uuid` (`uuid`), `Dec` (`numeric`, exact) or `Value` (`jsonb`, needs `import
Json.Value`), a `Maybe` of one (nullable), or a type of the program with
one tag that holds one of these (`type LinkId = LinkId Uuid`). Give ids such
a type: the database stores what it holds, and a query only compares it with
the same type (`link.id == "x"` is P403). For JSON, `Time.toIso8601` and
`Time.fromIso8601`, `Uuid.toString` and `Uuid.fromString` (a `Maybe`); route
an id with `Maybe.map ShowLink (Uuid.fromString id)`. A `Dec` goes to JSON
with `E.dec` and comes from it with `D.dec`; sums and averages of a `Dec` stay
`Dec`. A `Value` column is only compared with `Nothing` in a query (no order,
no `==`): decode it afterwards with `D.decodeValue`, and keep in mind that
Postgres reorders the keys of a `jsonb` object.

A policy can also be a function of the user and the row. It becomes a
Postgres row-level security policy, so the database itself keeps to it, also
for SQL by hand. Run a query as the user with `Db.runAs!`; with `Db.run!` the
user is nobody, and a policy that looks at the user is false.

```punk
table notes : Note
    key id
    read fn user note = note.public || note.owner == user.id
    insert fn user note = note.owner == user.id
    update fn user note = note.owner == user.id
    delete nobody

-- in an effect: notes = try Db.runAs! { id = "ann" } (notes |> Db.all)
```

The fields of the user (`user.id`) get their type from the column they meet,
and Roc checks that the record given to `Db.runAs!` has them. A policy uses
the columns, the fields of the user and constants. The app's database role
must keep to row-level security: the host refuses a superuser or a role with
`BYPASSRLS`.

A module can declare tables and expose them (`module Tables exposing
(Note, notes)`); a module that imports them (`import Tables exposing (notes)`)
starts queries from `notes` or `Tables.notes`. The app's `schema.sql` holds
every table of the program, also those of the modules it imports, and a
`migrate` stays in the module next to its table. A tag of another module's
type is written `Tables.UserId` (or `UserId` when the import exposes
`UserId(..)`).

When a table changes, the program doesn't compile (P405) until `punk check
--schema` has added a version to `schema.sql`. A new table, a new `Maybe`
column and a new policy need nothing more; any other change needs a
migration from the old row to the new one:

```punk
migrate links
    fn old = { old | createdAt = old.created, owner = "anonymous" }
```

`createdAt = old.created` renames a column, another value is computed in the
database for the rows there are (as in a query, without values from
outside), and an old column the new row doesn't take is dropped. A constant time is
`Time.millisToPosix 0`.

A renamed table says `migrate links from urls` (with a function below it when
its columns change too); a table that goes, with its rows, is `remove table
visits`. A table gone from the program without one of these doesn't compile.

`punk check --schema` records explicit directives in `migrations/NNNN.punk`
beside `schema.sql`, together with the SHA-256 of that SQL version. Commit
both generated files, then remove the directives from the active modules.
The host refuses to start when the database schema is newer than the app's
bundled schema. A rollback of the app leaves the database history intact.

A Postgres query expression may nest at most 14 levels (P402). Split
top-level `&&` conditions into separate `Db.filter` steps. Group a long
`||` chain with parentheses, as in `(a || b) || (c || d)`, to keep it shallow.

```punk
Db.join : table -> (row -> row2 -> Bool) -> query -- JOIN ... ON; the steps after it take a row of each
Db.leftJoin : table -> (row -> row2 -> Bool) -> query -- LEFT JOIN: the steps after it take a row and a Maybe row2
Db.filter : (row -> Bool) -> query -> query -- several filters: AND
Db.byKey : keyRecord -> query -> query -- exactly every declared key field, once on a base table

-- GROUP BY: subsequent steps take the key and the rows.
-- A Db.filter after it keeps groups (HAVING).
Db.groupBy : (row -> key) -> query -> query
Db.count : rows -> Int -- in the map after a groupBy: COUNT(*)
Db.sum : (row -> number) -> rows -> number -- SUM; Db.min, Db.max keep the column type
Db.avg : (row -> number) -> rows -> Float -- AVG
Db.sortBy : (row -> key) -> query -> query -- ORDER BY ... ASC; the last sortBy decides first
Db.sortByDescending : (row -> key) -> query -> query
Db.drop : Int -> query -> query -- OFFSET. Counts at or below zero keep all rows.
Db.take : Int -> query -> query -- LIMIT. Counts at or below zero return no rows.
Db.map : (row -> b) -> query -> query -- .url, or a record { url = l.url, ... }
Db.all : query -> Db.Query (List row) -- ends a query
Db.first : query -> Db.Query (Maybe row) -- LIMIT 1
Db.insert : row -> table -> Db.Query Int -- the number of rows changed
Db.insertIfNew : row -> table -> Db.Query Int -- ON CONFLICT DO NOTHING: 0 when the key is taken
Db.update : (row -> row) -> query -> Db.Query Int -- (fn l = { l | url = new }), after filters
Db.delete : query -> Db.Query Int
Db.run! : Db.Query a => Result a _ -- errors: PgErr { code, message }, RowErr Str
Db.runAs! : user -> Db.Query a => Result a _ -- as the user, for the policies; 42501 when one refuses
Db.transaction! : ({} => Result a e) => Result a e -- Ok commits, Err rolls back
Db.transactionAs! : user -> ({} => Result a e) => Result a e
Db.toSql : Db.Query a -> Str -- the Postgres renderer's SQL template, with placeholders
```

Joins, sorting and paging stay one SQL statement. The steps come in this
order: `join` (or `leftJoin`), `filter`, `groupBy` (and filters of groups),
`sortBy`, `drop`, `take`, `map`; after a `join` each
function takes a row of each table, and the query ends with a `map` that
names what it gives:

```punk
publicNotes : Db.Query (List { name : Str, body : Str })
publicNotes =
    notes
        |> Db.join people (fn note person = note.owner == person.id)
        |> Db.filter (fn note _ = note.public)
        |> Db.sortBy (fn note _ = note.body)
        |> Db.sortBy (fn _ person = person.name) -- by name, then by body
        |> Db.take 20
        |> Db.map (fn note person = { name = person.name, body = note.body })
        |> Db.all
```

A `leftJoin` keeps the rows that have no match: the joined row is a `Maybe`
(in its own condition it isn't). Take a column with `Maybe.map .name person`,
or test `person == Nothing`. A `groupBy` gives one row for each key, and the
`map` after it says what: the key, and aggregates of the rows. A `filter`
after the `groupBy` takes the key and the rows, and keeps groups (`HAVING`).
After a `join`, the key and the functions of the aggregates take a row of each
table.

```punk
allPublicNotes : Db.Query (List { name : Maybe Str, body : Str })
allPublicNotes =
    notes
        |> Db.leftJoin people (fn note person = note.owner == person.id)
        |> Db.filter (fn note _ = note.public)
        |> Db.map
            (fn note person =
                { name = Maybe.map .name person, body = note.body }
            )
        |> Db.all


writers : Db.Query (List { owner : Str, count : Int, first : Str })
writers =
    notes
        |> Db.groupBy .owner
        |> Db.sortBy (fn owner _ = owner)
        |> Db.map
            (fn owner rows =
                { owner, count = Db.count rows, first = Db.min .body rows }
            )
        |> Db.all


busyWriters : Db.Query (List { name : Str, count : Int, last : Str })
busyWriters =
    notes
        |> Db.join people (fn note person = note.owner == person.id)
        |> Db.groupBy (fn _ person = person.name)
        |> Db.filter (fn _ rows = Db.count rows >= 2)
        |> Db.map
            (fn name rows =
                { name
                , count = Db.count rows
                , last = Db.max (fn note _ = note.body) rows
                }
            )
        |> Db.all
```

A transaction runs a function of queries on one connection: all of its
changes hold when it gives `Ok`, none when it gives `Err`. The queries in
`Db.transactionAs! user` run as that user (`Db.runAs! user`); transactions
don't nest.

```punk
pinOnly! user id =
    _ =
        try Db.runAs! user (unpinAll user.id)

    count =
        try Db.runAs! user (pin id)

    if count == 0 then
        Err NotFound

    else
        Ok count

-- Db.transactionAs! user (fn _ = pinOnly! user id)
```

Column types: `Str`, `Int`, `Float`, `Bool`, and `Maybe` of one of these
(a column that can be NULL; compare it with `== Nothing`). The functions of
`filter`, `map` and `update` are written in the query (`fn link = ...`) and
use only the row's fields, values from outside the query (they become
parameters), `==`, `/=`, `<`, `<=`, `>`, `>=`, `&&`, `||`, `not`, `+`, `-`,
`*` and `++`; anything else is P402: compute it before the query. A query
has at most one `map`, `take` and `drop`; `update` and `delete` only take
filters. A table's name is not a value: it only starts a query. For what the
query language can't do yet (subqueries, `UNION`, window functions), write the
SQL yourself with `Sql.query`:

### Postgres: SQL by hand

The database the wiring gives the app. A query is SQL written in the program
plus its parameters (`$1`, `$2`, ...); a row decoder reads the rows, as
`json.Decode` reads JSON. The SQL of `Sql.query` has to be a string literal
without `${...}` (rule P301): values always go in as parameters. The
compiler reads the SQL against the module's `table` declarations (P303): the
tables and columns must exist, a parameter has the type of the column it
meets (`created > $1` is `Sql.posix`, `LIMIT $1` is `Sql.int`), and the list
has exactly `$1` up to the last one.

```punk
import Platform.Postgres as Postgres
import Platform.Sql as Sql
import Platform.Row as Row

-- with `table links : Link` in the module; Link has url : Str and hits : Int
visitsRow : Row.Decoder Visits
visitsRow =
    Row.map2 (fn url hits = { url, hits })
        (Row.field "url" Row.text)
        (Row.field "hits" Row.int)

busiest : Int -> Sql.Query
busiest n =
    Sql.query "SELECT url, hits FROM links WHERE hits > 0 ORDER BY hits DESC LIMIT $1" [Sql.int n]

-- in an effect: visits = try Postgres.rows! visitsRow (busiest 10)
```

```punk
Sql.query : Str -> List Sql.Param -> Sql.Query -- the Str must be a literal (P301)
Sql.text : Str -> Sql.Param -- also Sql.int (Int), Sql.float, Sql.bool, Sql.dec, Sql.json (text), Sql.null
Sql.nullable : (a -> Sql.Param) -> Maybe a -> Sql.Param
Row.field : Str -> Row.Column a -> Row.Decoder a -- by column name
Row.int, Row.float, Row.text, Row.bool : Row.Column _ -- Row.nullable : Row.Column a -> Row.Column (Maybe a)
Row.posix, Row.uuid, Row.dec, Row.json (its text) : Row.Column _ -- Row.tryColumn Value.parse Row.json
Row.map, Row.map2 ... Row.map5, Row.succeed, Row.fail, Row.andThen
Postgres.rows! : Row.Decoder a -> Sql.Query => Result (List a) _
Postgres.row! : Row.Decoder a -> Sql.Query => Result (Maybe a) _ -- more than one row is a RowErr
Postgres.execute! : Sql.Query => Result U64 _ -- the number of rows changed
-- errors: PgErr { code : Str, message : Str } (code is the SQLSTATE, "23505" = unique violation), RowErr Str
```

Columns are read as bool, int (`int2/4/8`), float (`float4/8`), text,
time, UUID, JSON text, or decimal (`numeric`). Use `Row.posix`, `Row.uuid`,
`Row.json`, and `Row.dec` for the corresponding columns. A parameter must
have the type the query expects (`Sql.int` for an `integer` column).
Raw SQL calls take part in an open `Db.transaction!` with matching settings.
Outside it, each query commits on its own.

### Mongo: documents

The document database the wiring gives the app; the wiring also says which
collections it may read or change. Documents are written with `Bson` (as
`Json.Encode`) and read with `Doc` decoders (as `Json.Decode`). Searches are
`Filter`s, changes `Update`s: the host writes Mongo's operators, a value is
always data, and collection and field names are string literals (P302).

```punk
import Platform.Mongo as Mongo
import Platform.Bson as Bson
import Platform.Doc as Doc
import Platform.Filter as Filter
import Platform.Update as Update


links : Mongo.Collection
links =
    Mongo.collection "links"


linkDecoder : Doc.Decoder Link
linkDecoder =
    Doc.map2 (fn url created = { url, created })
        (Doc.field "url" Doc.text)
        (Doc.field "created" Doc.int)


findLink! : Str => Result (Maybe Link) _
findLink! id =
    links
        |> Mongo.find (Filter.equals "_id" (Bson.text id))
        |> Mongo.first! linkDecoder
```

```punk
Mongo.collection : Str -> Mongo.Collection -- the Str must be a literal (P302)
Mongo.find : Filter -> Mongo.Collection -> Mongo.Find
Mongo.sortBy, Mongo.sortByDescending : Str -> Mongo.Find -> Mongo.Find -- the last one decides first
Mongo.drop, Mongo.take : Int -> Mongo.Find -> Mongo.Find
Mongo.all! : Doc.Decoder a -> Mongo.Find => Result (List a) _
Mongo.first! : Doc.Decoder a -> Mongo.Find => Result (Maybe a) _
Mongo.count! : Mongo.Find => Result Int _
Mongo.insert! : Bson.Value -> Mongo.Collection => Result () _ -- a taken _id is code "11000"
Mongo.insertIfNew! : Bson.Value -> Mongo.Collection => Result Bool _ -- False when the _id is taken
Mongo.update! : Filter -> List Update -> Mongo.Collection => Result Int _ -- documents matched
Mongo.delete! : Filter -> Mongo.Collection => Result Int _
Mongo.lookup : Str -> { from : Mongo.Collection, localField : Str, foreignField : Str } -> Mongo.Find -> Mongo.Find -- $lookup: a new list field
Mongo.group : Str -> List (Str, Mongo.Accumulator) -> Mongo.Find -> Mongo.Find -- $group by the field (its _id); sortBy/drop/take come after it
Mongo.count : Mongo.Accumulator
Mongo.sum, Mongo.min, Mongo.max, Mongo.avg : Str -> Mongo.Accumulator
Mongo.transaction! : ({} => Result a _) => Result a _ -- all changes hold on Ok, none on Err; needs a replica set ("20" without)
Mongo.index, Mongo.unique : List Str -> Mongo.Collection -> Mongo.Collection -- only in a collection's declaration (P304)
Mongo.validate : Doc.Decoder a -> Mongo.Collection -> Mongo.Collection -- the decoder's JSON schema becomes the validator ("121" for another document)
Filter.equals, notEquals, lessThan, atMost, greaterThan, atLeast : Str -> Bson.Value -> Filter
Filter.oneOf : Str -> List Bson.Value -> Filter -- Filter.exists, Filter.missing : Str -> Filter
Filter.all, Filter.any : List Filter -> Filter -- Filter.everything : Filter
Update.set : Str -> Bson.Value -> Update -- Update.unset : Str -> Update, Update.increment : Str -> Int -> Update
Bson.text, Bson.int, Bson.float, Bson.bool, Bson.objectId (hex Str), Bson.time (ms Int) -- Bson.null
Bson.list : List Bson.Value -> Bson.Value -- Bson.object : List (Str, Bson.Value) -> Bson.Value
Bson.nullable : (a -> Bson.Value) -> Maybe a -> Bson.Value
Doc.field : Str -> Doc.Decoder a -> Doc.Decoder a -- Doc.optionalField : Str -> Doc.Decoder a -> Doc.Decoder (Maybe a)
Doc.text, Doc.int, Doc.float, Doc.bool, Doc.objectId, Doc.time : Doc.Decoder _
Doc.list, Doc.nullable, Doc.map ... Doc.map5, Doc.andThen, Doc.oneOf, Doc.succeed, Doc.fail, Doc.decode
-- errors: MongoErr { code : Str, message : Str } ("11000" duplicate key, "13" collection not allowed, "6" no server), DocErr Str
```

### JSON: the `json` package

Elm's `Json.Decode` and `Json.Encode`, as the modules `Decode` and `Encode`
of the package `json` that comes with punk (add `Json: "json"` to the app
header):

```punk
import Json.Decode as D
import Json.Encode as E


type alias Link =
    { url : Str, created : Int }


link : D.Decoder Link
link =
    D.map2 (fn url created = { url, created })
        (D.field "url" D.string)
        (D.field "created" D.int)


decodeLink : Str -> Result Link D.Error
decodeLink text =
    D.decodeString link text


encodeLink : Link -> Str
encodeLink value =
    E.encode
        0
        (E.object
            [("url", E.string value.url), ("created", E.int value.created)]
        )
```

Use `D.errorToString` to turn a decode error into a message.

Decoders: `string int float dec bool null value list keyValuePairs field at index
maybe nullable oneOf succeed fail map map2 ... map8 andMap andThen lazy`. Encoders:
`string int float dec bool null list object dict`, and `E.encode indent value`.
For more than eight fields, use `D.succeed f |> D.andMap (D.field ...) |> ...`
with `f` curried by hand, one `fn` in parentheses per field:
`(fn title = (fn body = { title, body }))`. A recursive decoder refers to
itself through `D.lazy (fn _ = tree)`. `Value` (`import
json.Value`) is the JSON tree; `Value.parse : Str -> Result Value Str`.
Do not compare a `Value` or a `D.Error` with `==` (the compiler hangs); compare
the encoded text instead. A top-level decoder built from nested functions
(`andThen`, or Pipeline-style `optional`) can crash Roc with "Boxy lowering
invariant violated" (#439). Then write that decoder inside
`D.lazy (fn _ = ...)`, or make it a function `{} -> D.Decoder a`.

### The text platform

`platform = "text"` makes a text module: one pure function from text to
text, built as WebAssembly for JavaScript (Node, a VS Code extension, a web
page). The app exposes `run`:

```punk
module Main exposing (run)

run : Str -> Str
run input =
    "Hello, ${String.trim input}!"
```

There are no effects and no platform modules, and `punk.toml` has no
`[capabilities]` or `[limits]`. Structured input and output are JSON text
through the `json` package. An error the caller should see goes in the
output (`{"ok": false, "error": ...}`); a crash (integer overflow, out of
memory) throws a `PunkError` in JavaScript, and the next call starts fresh.

`punk build` writes `build/<name>.wasm`, `build/<name>.mjs` and
`build/<name>.cjs`. `punk test` runs the `expect`s; there is no `punk run`.
It is built for speed by default. `opt = "size"` under `[app]` in
`punk.toml` (or `punk build --opt=size`) builds it for size instead. That only
pays off for a large module: the JSON Schema renderer goes from 5 MB and an
8-minute build to 0.67 MB and 1 minute, but renders about 7 times slower and
needs twice the memory. A small module gets bigger (#437).

```js
import { load } from "./build/greeter.mjs";
const app = await load(await readFile("build/greeter.wasm"));
app.run("Ada");
```

For a command-line version, keep the logic in its own module and call it
from a `cli` app: `main! _ = Stdout.line! (Banner.answer (Stdin.readAll! ()))`.
See `examples/text-module` and the skill `punk-text-module`.

### The browser platform

`platform = "browser"` makes a web page from the same `Element` + TEA app
shape as the tui platform ([ADR 0027](docs/adr/0027-shared-element-ui-layer.md)):
`init`, `update`, `view : Model -> Element Msg` and `subscriptions`, with
`Platform.Element`, `Font`, `Background`, `Border`, `Events`, `Input` and
`Region` exactly as in the terminal. The app is built as WebAssembly; a fixed shim
(`browser.mjs`) draws each frame into the DOM. There is no HTML in the
language: text is always text, an `Element.id "count"` becomes the DOM id
`punk-app-count`, and buttons, text inputs, checkboxes and radio options are
real `<button>`, `<input>` and `<label for>` elements.

```punk
view : Model -> Element Msg
view model =
    Element.row [Element.spacing 8]
        [ Input.button [Border.width 1, Element.id "plus"]
            { onPress = Just Increment, label = Element.text "+" }
        , Element.el [Element.id "count"] (Element.text (String.fromInt model.count))
        ]
```

An `Element.inFront` with a button or input in it is a dialog: focus goes
in, Tab stays in, the page behind is inert, and focus returns when it
closes. Give the items of a list that changes order an `Element.id`, so each
keeps its DOM element (and focus) when it moves.

`Platform.Cmd` has `Cmd.none`, `Cmd.batch`, `Cmd.focus "id"`,
`Cmd.blur`, `Cmd.scrollToTop` and `Cmd.scrollTo "id"` (no-ops in the
terminal); `Platform.Sub` has `Sub.onKey` and `Clock.every`.
`Platform.Time` is the terminal's (`Time.here`, `toHour zone posix`, ...):
the page's zone, with `clock = true` under `[capabilities]`, the only other
capability a browser app may have.

Routes are the URL's fragment (`#/matches/12`), through `Platform.Nav`
instead of Elm's `Browser.application`:

```elm
subscriptions _ =
    Nav.onFragment Route        -- "/matches/12" for #/matches/12

update msg model =
    case msg of
        Route fragment -> ({ model | page = parseRoute fragment }, Cmd.none)
        Open id -> (model, Nav.push ("/matches/" ++ String.fromInt id))
```

`Nav.onFragment` sends the fragment (without `#`, decoded) when the
subscription becomes active and after every change: `Nav.push`,
`Nav.replace`, `Nav.back`, the back and forward buttons, a typed fragment.
Parse it yourself (`String.split "/"`). A link is a button that runs
`Nav.push`; there are no URLs in the view and no path routes.

For another layout on a phone, ask for the size of the window:

```elm
import Platform.Viewport as Viewport

subscriptions _ =
    Viewport.onResize Resized   -- Resized { width : Int, height : Int }
```

`Viewport.onResize : ({ width : Int, height : Int } -> msg) -> Sub msg`
sends the size in CSS pixels, without the scroll bar, when the subscription
becomes active (before the browser paints the first view) and after every
change of the window. Keep it in the model and compare:
`if model.width < 600 then ...`. There is no `getViewport`, no
`Element.classifyDevice` and no media query. The browser only.

HTTP is Elm's `Http` with the answer as RemoteData (ADR 0030):

```elm
import Platform.Http as Http
import Platform.RemoteData as RemoteData exposing (RemoteData(..), WebData)
import Json.Decode as D

init =
    ( { items = Loading }
    , Http.get { url = "/api/items", expect = Http.expectJson GotItems (D.parse (D.list item)) }
    )

view model =
    case model.items of
        NotAsked -> Element.none
        Loading -> Element.text "Loading…"
        Failure err -> Element.text (Http.errorText err)
        Success items -> itemList items
```

`Http.post { url, body, expect }` and `Http.request { method, headers, url,
body, expect, timeout }` (timeout in ms, `Nothing` for 30 s) too; bodies are
`Http.emptyBody`, `Http.jsonBody (E.encode 0 value)` and
`Http.stringBody mime text`, headers `Http.header name value`. Unlike Elm:
an `expect` gives a `WebData a` (`RemoteData Http.Error a`), not a
`Result`; `expectJson` takes `D.parse decoder`; `Http.Error` is `BadUrl Str
| NotAllowed Str | Timeout | NetworkError | BadStatus Int Str | BadBody
Str`, where `NotAllowed` is a request the page refused before sending (an
origin not allowed, a header the browser forbids such as `Cookie`, a body
over 16 MiB, more than 64 at once) and `BadStatus` carries the body;
redirects are not followed (`NetworkError`).

For the headers of an answer, or the body of one that failed, there is Elm's
`Http.expectStringResponse toMsg toResult`. `toResult` gets the whole answer
and gives a `Result` with an error type of the app's own; the message gets a
`RemoteData` of that error:

```elm
type Problem = TooMany Str | Other

type Msg = Saved (RemoteData Problem Str)

save body =
    Http.post { url = "/api/items", body = body, expect = Http.expectStringResponse Saved toSaved }

toSaved : Http.Response Str -> Result Str Problem
toSaved response =
    case response of
        Http.GoodStatus_ _ body -> Ok body
        Http.BadStatus_ metadata _ ->
            if metadata.statusCode == 429 then
                Err (TooMany (Maybe.withDefault "60" (Dict.get "retry-after" metadata.headers)))
            else
                Err Other
        _ -> Err Other
```

The other cases are `BadUrl_ Str`, `NotAllowed_ Str`, `Timeout_`,
`NetworkError_` and `BadBody_ Str`. `Http.Metadata` is `{ url, statusCode,
statusText, headers }`, with `headers : Dict Str Str` and lowercase names. From
another origin the page sees only a few safe headers and those that server
names in `Access-Control-Expose-Headers`.

Every origin the page calls is in `punk.toml`:

```toml
[capabilities.http]
allow = ["self", "https://api.example.com"]
```

`"self"` is the page's own origin (a URL such as `"/api/items"`); `http:`
only for `localhost`, `127.0.0.1` and `[::1]`. A literal URL outside
`allow` is P501, the page checks every request before it sends it, and the
page's `connect-src` allows only these.

The browser's storage (`localStorage`) is `Platform.Storage`, with
`storage = true` under `[capabilities]`:

```elm
init = ( model, Storage.get "settings" GotSettings )   -- GotSettings (Maybe Str)

update msg model =
    case msg of
        Save -> ( model, Storage.set "settings" (E.encode 0 (encode model)) Saved )
        Saved (Err Storage.TooLarge) -> ...       -- Saved (Result {} Storage.Error)
        Forget -> ( model, Storage.remove "settings" )
```

`Storage.get` gives `Nothing` when there is no value, or when the browser
stores nothing for the page; `Storage.set` answers `Err Storage.TooLarge`
past a key of 256 bytes, a value of 64 KiB or 1 MiB for the app in all,
and `Err Storage.Unavailable` when the browser refuses. Values are text:
store JSON and decode it again. Keys are the app's own (the page stores
them under `punk:<app name>:`). Without `storage = true`, a use of
`Storage` is P501.

A "Copy" button puts text on the clipboard with `Platform.Clipboard`, and
`clipboard = true` under `[capabilities]`:

```elm
Clipboard.write : (Result {} Clipboard.Error -> msg) -> Str -> Cmd msg

update msg model =
    case msg of
        Copy -> ( model, Clipboard.write Copied model.link )
        Copied (Ok _) -> ( { model | note = "Copied" }, Cmd.none )
        Copied (Err Clipboard.Unavailable) -> ( { model | note = "Select the link" }, Cmd.none )
```

Return it from the `update` for the click itself: without a click or a key
press just before, the answer is `Err Clipboard.Unavailable`, as on a page
that isn't secure. So keep the text on the page too. There is no way to read
the clipboard. Besides `storage`, `clipboard` and `clock` (for `Clock.every`
and `Time.here`), a browser app has no `[capabilities]`, and no `[limits]`.

A browser app's own fonts are files in the project, listed under `[fonts]`
in `punk.toml` with the family `Font.family` names them by:

```toml
[fonts]
"fonts/Inter.woff2" = { family = "Inter" }
"fonts/Inter-Bold.woff2" = { family = "Inter", weight = 700 }
"fonts/Inter-Italic.woff2" = { family = "Inter", style = "italic" }
```

`weight` (100 to 900, 400 when left out) and `style` (`"normal"` or
`"italic"`) say which face the file is. A file is a `.woff2`, `.woff`,
`.ttf` or `.otf`; a URL is an error, since the page loads fonts from its own
origin only (`font-src 'self'`). Then `Font.family ["Inter", "sans-serif"]`.
`punk build` copies the files to `build/fonts/` and writes their
`@font-face` rules in `build/fonts.css`. `punk build`
writes `build/` with `app.wasm`, `index.html` (with a strict
Content-Security-Policy), `_headers` (the same policy as HTTP headers, for
Netlify and Cloudflare Pages), `start.mjs`, `browser.mjs` and `browser.css`:
serve that folder as static files. `punk test` runs the `expect`s; there is
no `punk run`. `opt = "size"` under `[app]` works as for a text module. `punk new
browser <name>` starts one (a small form). See `examples/browser-counter`,
`examples/tutorial/bookshelf` (Http, routes, storage and scrolling in one
app, with its tutorial page "A web page that loads data") and the skill
`punk-browser-app`.

Links and images are elm-ui's, and `punk.toml` says where they may lead
(ADR 0027, amendment "links and images"):

```elm
Element.link [] { url = "#/teams/3", label = Element.text "Team" }
Element.newTabLink [] { url = "https://en.wikipedia.org/wiki/Punk", label = Element.text "Wikipedia" }
Element.image [Element.width (Element.px 24)] { src = "assets/flags/nl.svg", description = "Netherlands" }
```

```toml
[assets]
dir = "assets"                         # copied to build/assets/

[capabilities.links]
allow = ["https://en.wikipedia.org"]   # and fragments and the site's own pages
mailto = true                          # mailto: links

[capabilities.images]
allow = ["https://crests.example.com"]
```

An image path is `assets/...` with no `/` in front. A literal URL outside
these rules is P501; one from data that isn't allowed leaves a link as its
label and an image as its description. A link to `/help` loads another
page, which the static host must serve: use fragment routes for the app's
own screens, and `Input.button` for actions. In the terminal a link is
underlined and focusable, and Enter hands an allowed `https://` or
`mailto:` URL to the program (`App::on_link(links(), |url| ...)`).

### Markdown: the `markdown` package

A CommonMark subset as data, for help texts, notes and comments in an
`Element` app (browser or tui). It comes with punk: add
`Markdown = "markdown"` under `[packages]`. `Markdown.parse` makes
blocks; `Renderer.render` turns them into views with a record of functions
the app writes, since a package can't make an `Element` itself:

```elm
import Markdown.Block as Markdown exposing (Inline)
import Markdown.Renderer as Renderer

Element.column [Element.spacing 12] (Renderer.render renderer (Markdown.parse text))

renderer : Renderer.Renderer (Element Msg)
renderer =
    { heading = fn level children = Element.paragraph [Font.size (32 - 4 * level), Font.bold] children
    , paragraph = fn children = Element.paragraph [] children
    , codeBlock = fn language code = Element.column [Font.family ["monospace"]] (List.map Element.text (String.lines code))
    , blockQuote = fn children = Element.column [Element.paddingXY 12 0] children
    , bulletList = fn items = Element.column [] (List.map (fn item = Element.row [Element.spacing 8] [Element.text "•", Element.column [] item]) items)
    , orderedList = fn first items = Element.column [] (List.indexedMap (fn i item = Element.row [Element.spacing 8] [Element.text (String.fromInt (first + i) ++ "."), Element.column [] item]) items)
    , thematicBreak = Element.el [Element.width Element.fill, Border.widthEach { top = 1, right = 0, bottom = 0, left = 0 }] Element.none
    , inline = fn run = Element.el (if run.strong then [Font.bold] else []) (Element.text run.text)
    }
```

A run (`Inline`) is `{ text, emphasis, strong, code, link : Maybe Str }`.
Blocks: `Heading Int (List Inline)`, `Paragraph`, `CodeBlock language code`,
`BlockQuote`, `BulletList`, `OrderedList first items`, `ThematicBreak`.
It reads headings, emphasis, strong, code spans and blocks, links, quotes,
nested lists and rules; HTML stays text, images show their text, and
tables, reference links and indented code are not read. Show a link as
styled text until punk has links (#364). See `examples/markdown-preview`.

### The tui platform

`platforms/tui` is for terminal apps (on ambit's tui platform), in the Elm
architecture. The app exposes its `Model` and `Msg` types and `main`.
This example uses `platform = "tui"` under `[app]`, and `files = "read"`
under `[capabilities]` in `punk.toml`, with the app in `src/Main.punk`.

```punk
module Main exposing (Model, Msg, main)

import Platform.Tui as Tui
import Platform.Cmd as Cmd
import Platform.Sub as Sub
import Platform.Element as Element
import Platform.Font as Font
import Platform.File as File


type alias Model =
    { books : List Str }


type Msg
    = Loaded (Result Str Str)
    | Pressed Tui.Key


main =
    { init = init, update = update, view = view, subscriptions = subscriptions }


init : (Model, Cmd Msg)
init =
    ({ books = [] }, File.read "library.txt" Loaded)


update : Msg -> Model -> (Model, Cmd Msg)
update msg model =
    case msg of
        Pressed (Char "q") ->
            (model, Cmd.quit)

        Loaded (Ok text) ->
            ({ books = String.lines text }, Cmd.none)

        _ ->
            (model, Cmd.none)


subscriptions : Model -> Sub Msg
subscriptions _ =
    Sub.onKey Pressed


view : Model -> Element Msg
view model =
    Element.column [Element.width Element.fill]
        ([Element.el [Font.bold] (Element.text "Books")] ++ List.map Element.text model.books)
```

`init` is a value. The platform asks for `subscriptions` again after each update.

```punk
Tui.Key = Char Str | Ctrl Str | Alt Str | Enter | Esc | Backspace | Delete | Tab | BackTab
        | Up | Down | Left | Right | Home | End | PageUp | PageDown | Insert | F Int
Cmd.none, Cmd.quit : Cmd msg
Cmd.batch : List (Cmd msg) -> Cmd msg
Cmd.after : Int -> msg -> Cmd msg -- milliseconds
Cmd.map : (a -> b) -> Cmd a -> Cmd b
Sub.none : Sub msg
Sub.batch : List (Sub msg) -> Sub msg
Sub.map : (a -> b) -> Sub a -> Sub b
Sub.onKey : (Tui.Key -> msg) -> Sub msg
Sub.onPaste : (Str -> msg) -> Sub msg
Sub.onResize : (Int -> Int -> msg) -> Sub msg -- columns, rows: once at the start, then on a change
File.read : Str -> (Result Str Str -> msg) -> Cmd msg -- only in the app's folder
File.list : Str -> (Result (List Str) Str -> msg) -> Cmd msg -- "" is the folder; folders end in /
Clock.now : (Int -> msg) -> Cmd msg -- milliseconds since 1970
Clock.every : Int -> (Int -> msg) -> Sub msg -- every this many milliseconds, with the time
Time.here : (Time.Zone -> msg) -> Cmd msg -- the zone, with its summer time 1970-2100; needs clock = true (tui and browser)
Time.utc : Time.Zone
Time.customZone : Int -> List { start : Int, offset : Int } -> Time.Zone -- minutes; the changes newest first, as Elm
Time.millisToPosix : Int -> Time.Posix -- and Time.posixToMillis
Time.toYear, Time.toDay, Time.toHour, Time.toMinute, Time.toSecond, Time.toMillis : Time.Zone -> Time.Posix -> Int
Time.toMonth : Time.Zone -> Time.Posix -> Time.Month -- Jan .. Dec
Time.toWeekday : Time.Zone -> Time.Posix -> Time.Weekday -- Mon .. Sun; names in the app's language are the app's
Cmd.focus : Str -> Cmd msg -- focus the element with this Element.id
Cmd.blur : Cmd msg
-- Host commands (ADR 0028): work the program that runs the app does; JSON text both ways.
Command.define : Str -> (arg -> Str) -> (Str -> Result reply Str) -> Command arg reply -- name, encoder, decoder
Command.run : Command arg reply -> arg -> (Result reply Command.Error -> msg) -> Cmd msg
Command.job : Str -> (arg -> Str) -> (Str -> Result progress Str) -> (Str -> Result done Str) -> Command.Job arg progress done
Command.start : Str -> Command.Job arg progress done -> arg -> (Command.Update progress done -> msg) -> Cmd msg -- under a key
Command.cancel : Str -> Cmd msg -- the job under this key: it ends with Done (Err Cancelled)
Command.Update progress done = Progress progress | Done (Result done Command.Error)
Command.Error = Failed Str | BadReply Str | Cancelled
-- Element (elm-ui's API, ADR 0027): the same view draws in the terminal and the browser.
-- Lengths are pixels: the terminal draws 8 px as a column and 16 px as a row.
Element.el : List (Element.Attribute msg) -> Element msg -> Element msg
Element.row, Element.column, Element.paragraph : List (Element.Attribute msg) -> List (Element msg) -> Element msg
Element.wrappedRow : List (Element.Attribute msg) -> List (Element msg) -> Element msg -- a row that goes on in a new line where full; spacingXY x y; children keep their own width (fill counts as shrink)
Element.table : List (Element.Attribute msg) -> { data : List record, columns : List (Element.Column record msg) } -> Element msg
Element.indexedTable : List (Element.Attribute msg) -> { data : List record, columns : List (Element.IndexedColumn record msg) } -> Element msg -- aligned columns; header stays pinned under scrollbarY
Element.text : Str -> Element msg -- wraps in a fill parent, else is cut with …
Element.link, Element.newTabLink : List (Element.Attribute msg) -> { url : Str, label : Element msg } -> Element msg -- "#/route", "/page", mailto: (mailto = true) or https:// of [capabilities.links] allow; else its label as text
Element.image : List (Element.Attribute msg) -> { src : Str, description : Str } -> Element msg -- "assets/..." of [assets] or https:// of [capabilities.images] allow; the terminal draws the description
Element.none : Element msg
Element.map : (a -> b) -> Element a -> Element b
Element.width, Element.height : Element.Length -> Element.Attribute msg
Element.fill, Element.shrink : Element.Length
Element.px, Element.fillPortion : Int -> Element.Length
Element.minimum, Element.maximum : Int -> Element.Length -> Element.Length
Element.padding, Element.spacing : Int -> Element.Attribute msg
Element.paddingXY, Element.spacingXY : Int -> Int -> Element.Attribute msg
Element.paddingEach : { top : Int, right : Int, bottom : Int, left : Int } -> Element.Attribute msg
Element.alignLeft, Element.centerX, Element.alignRight, Element.alignTop, Element.centerY, Element.alignBottom : Element.Attribute msg
Element.scrollbarY : Element.Attribute msg -- its children scroll; the inView one stays in sight
Element.inView : Element.Attribute msg
Element.behindContent, Element.inFront, Element.above, Element.below, Element.onLeft, Element.onRight : Element msg -> Element.Attribute msg -- nearby elements and overlays; clipped to screen, follow scrolled parent
Element.id : Str -> Element.Attribute msg -- for Cmd.focus, and to keep focus
Element.rgb255 : Int -> Int -> Int -> Element.Color
Element.rgb : Float -> Float -> Float -> Element.Color -- 0 to 1
Element.rgba : Float -> Float -> Float -> Float -> Element.Color -- the last is alpha, 0 to 1; the terminal draws alpha 0 as no colour, any other opaque
Element.rgba255 : Int -> Int -> Int -> Float -> Element.Color
Element.alpha : Float -> Element.Attribute msg -- opacity, the browser only
Element.pointer : Element.Attribute msg -- a hand cursor, the browser only
Element.clip, Element.clipX, Element.clipY : Element.Attribute msg -- the terminal always clips
Element.mouseOver, Element.focused, Element.mouseDown : List (Element.Attribute msg) -> Element.Attribute msg -- decorations in that state (colours, shadows, alpha, font weight/slant/lines; others are left out); focused = it or something in it has focus, and in the terminal replaces the reversed focus; the mouse states are the browser only
Font.bold, Font.italic, Font.underline, Font.strike : Element.Attribute msg
Font.hairline, Font.extraLight, Font.light, Font.regular, Font.medium, Font.semiBold, Font.extraBold, Font.heavy : Element.Attribute msg -- weights; the terminal draws semiBold and up as bold
Font.color : Element.Color -> Element.Attribute msg
Font.size : Int -> Element.Attribute msg -- the browser only
Font.family : List Str -> Element.Attribute msg -- the fonts to try, in order: a family of [fonts], or "serif", "sans-serif", "monospace"; the browser only
Font.letterSpacing, Font.wordSpacing : Float -> Element.Attribute msg -- pixels, the browser only
Font.alignLeft, Font.center, Font.alignRight : Element.Attribute msg
Background.color : Element.Color -> Element.Attribute msg
Border.width, Border.rounded : Int -> Element.Attribute msg
Border.widthEach : { top : Int, right : Int, bottom : Int, left : Int } -> Element.Attribute msg -- the terminal draws each side of 1 or more as a line
Border.widthXY : Int -> Int -> Element.Attribute msg
Border.solid, Border.dashed, Border.dotted : Element.Attribute msg -- the terminal uses ┄ ┆ and ┈ ┊
Border.shadow, Border.innerShadow : { offset : (Float, Float), size : Float, blur : Float, color : Element.Color } -> Element.Attribute msg -- the browser only
Border.glow, Border.innerGlow : Element.Color -> Float -> Element.Attribute msg -- the browser only
Border.color : Element.Color -> Element.Attribute msg
Border.title : Str -> Element.Attribute msg -- a title in the top of the frame
Events.onClick, Events.onFocus, Events.onLoseFocus : msg -> Element.Attribute msg
Events.onKey : (Tui.Key -> Maybe msg) -> Element.Attribute msg -- Nothing passes the key on
Input.button : List (Element.Attribute msg) -> { onPress : Maybe msg, label : Element msg } -> Element msg
Input.pressed : Bool -> Element.Attribute msg -- on Input.button: a button that is on or off
Input.text : List (Element.Attribute msg) -> { onChange : Str -> msg, text : Str, placeholder : Maybe (Input.Placeholder msg), label : Input.Label msg } -> Element msg
Input.multiline : List (Element.Attribute msg) -> { onChange : Str -> msg, text : Str, placeholder : Maybe (Input.Placeholder msg), label : Input.Label msg, spellcheck : Bool } -> Element msg
Input.currentPassword, Input.newPassword : List (Element.Attribute msg) -> { onChange : Str -> msg, text : Str, placeholder : Maybe (Input.Placeholder msg), label : Input.Label msg, show : Bool } -> Element msg
Input.numeric, Input.decimal : Element.Attribute msg -- on Input.text: a hint for a phone's keyboard; any text can still be typed
Input.checkbox : List (Element.Attribute msg) -> { onChange : Bool -> msg, icon : Bool -> Element msg, checked : Bool, label : Input.Label msg } -> Element msg
Input.defaultCheckbox : Bool -> Element msg
Input.radio, Input.radioRow : List (Element.Attribute msg) -> { onChange : a -> msg, options : List (Input.Option a msg), selected : Maybe a, label : Input.Label msg } -> Element msg -- one of several, below or beside each other; `a` is any type with `==`
Input.option : a -> Element msg -> Input.Option a msg
Input.placeholder : List (Element.Attribute msg) -> Element msg -> Input.Placeholder msg
Input.labelLeft, Input.labelRight, Input.labelAbove : List (Element.Attribute msg) -> Element msg -> Input.Label msg
Input.labelHidden : Str -> Input.Label msg
Region.mainContent, Region.navigation, Region.aside, Region.footer : Element.Attribute msg -- on an el, row, wrappedRow, column or paragraph
Region.heading : Int -> Element.Attribute msg -- level 1 to 6, on the same elements; bold in the terminal, no size of its own
Region.description : Str -> Element.Attribute msg -- a name for screen readers, on those, a button or a link
Region.current : Element.Attribute msg -- on the link to the current step
-- not as in elm-ui: with `labelAbove`, in the browser, `Element.height` on an input is the height of the label and the box together
```

`Input.pressed` and `Region.current` say what the model holds; they change
nothing themselves. The terminal draws them as `[on]`/`[off]` and `> ` before
the label; the browser tells a screen reader, and the look is up to the view:

```punk
Input.button
    [ Input.pressed model.bold
    , Background.color (if model.bold then blue else white)
    ]
    { onPress = Just BoldPressed, label = Element.text "Bold" }
```

A tag with arguments is a function, as in Elm: `File.read path Loaded`, and
given fewer values it waits for the rest: `List.map (Set "width") sizes`.
Effects are commands: the app has no `!` functions; the platform does the
work off the screen's thread and answers with a `Msg`. Keys, pastes, the
terminal's size and timers come only through `subscriptions`, and events of
the view through its attributes. Focus belongs to the platform: Tab moves it
through inputs and elements with `onClick` or `onKey`, Enter or Space presses
a button, and a text input is edited where it is. `Input.multiline` keeps
Enter (a new line) and Up and Down (except on its first and last line), and
grows with its lines; a password shows a dot per character unless `show`. A
radio group is one stop for Tab, at the chosen option or else the first; the
arrows choose the next or previous option, round the ends, and Space chooses
the one with focus. `onChange` comes only for another value than `selected`.
Give each option a value of its own (a custom type), and no controls inside. A
key goes to the focused input, then to `Events.onKey` of the focused element
and its ancestors, then to `Sub.onKey`; a key nothing uses doesn't reach
`update`. A focusable `Element.inFront` overlay traps `Tab`/`BackTab` and
makes background elements inert, restoring focus when closed; because
unconsumed keys still reach `Sub.onKey`, guard global shortcuts while a dialog
is open.
Terminals honour `NO_COLOR` via `punk_tui::Colors::detect_env` (foreground and
background colours reset when `NO_COLOR` is set and non-empty, while modifiers
and reversed focus stay).

Work the platform has no command for (copying to a device, a scan, a
network call) is a host command of the program that runs the app. List it
in `punk.toml` (a name the list lacks is error P501):

```toml
[tui.commands]
"catalog.scan" = {}                                  # Command.define
"books.copy"   = { progress = true, serial = true }  # Command.job; one at a time
```

```punk
copyBooks : Command.Job (List Str) Progress Int
copyBooks =
    Command.job
        "books.copy"
        (fn ids = E.encode 0 (E.object [("books", E.list E.string ids)]))
        (D.parse (D.map2 (fn done total = { done, total }) (D.field "done" D.int) (D.field "total" D.int)))
        (D.parse (D.field "copied" D.int))

-- in update: (model, Command.start "copy" copyBooks model.marked Copied)
--   Copied (Progress p) -> ...   any number of times, only the newest while busy
--   Copied (Done (Ok n)) -> ...  exactly once; Err Cancelled after Command.cancel "copy"
```

The name is written in quotes right after `Command.define` or `Command.job`;
`Command.job` if and only if `progress = true`. Starting a key again
supersedes its run. The program that runs the app implements the generated
Rust trait `Commands` (one method per name, `.` becomes `_`) and wires it
with `.with_commands(...)` (see `examples/library/`). To stream results,
don't use progress (the app sees only the newest while it is busy): run a
command per page and ask for the next page when one arrives, as
`examples/catalog/` does. A failed command is a message like any other:
show why and let the user try again; the app keeps running. The old `View`
module is gone since v0.1.11 (P601). Like a server, a
terminal app is not run with `punk app.punk`: a small Rust crate links it
and tests it on ambit's sim (see `platforms/tui/README.md` and
`examples/library/`). To embed a punk TUI app inside an existing Rust binary
(own `main`, restart loop after saving settings, offline build), see
"Embedding a punk app in your Rust program" in `platforms/tui/README.md` and
`examples/embed/`. `compare` does not take `Str`; use `String.compare`
(UTF-8 byte / Unicode code-point order, not locale collation: `"é"` sorts
after `"z"`, uppercase before lowercase).

#### Porting a terminal app

To move an existing Rust TUI into punk while keeping `main`, CLI parsing,
settings validation, native handles, and safety rules in Rust, follow the
`punk-port-tui` skill (`skills/punk-port-tui/SKILL.md`):

1. **Inventory** screens, model fields, messages, keys, effects, and Rust
   capability traits/invariants before writing punk code.
2. **Map** model, `update`, and `view` to punk (`Element` + TEA,
   `Element.table` / `Element.indexedTable` for aligned columns). Map each
   effect to a host command or job under `[tui.commands]` (use paged commands
   for streamed lists, because progress coalesces). Keep safety rules
   (no-overwrite, readback verification, atomic `.part` + rename, "a refused
   operation writes nothing") and opaque-ID validation in Rust handlers. Keep
   file settings separate from CLI overrides so saving never persists one-off
   flags.
3. **Embed** the punk app's generated `ui/.punk/host/` crate as a library path
   dependency (`examples/embed/`), pin `punk --version` in `build.rs`, and
   restart via an outer loop + host flag after `Cmd.quit`. Migrate one screen
   at a time behind a Cargo feature, removing duplicate Rust UI code as each
   screen reaches parity.
4. **Prove parity** with golden screens on ambit's sim (`ambit_tui_sim::Sim`),
   handler invariant tests, and the program's own PTY suite (terminal restored
   on normal quit, restart, and handler panic) before switching the default.
5. **Check** with `punk fmt`, `punk check --json`, `cargo fmt --check`,
   `cargo clippy --locked --all-targets -- -D warnings`, `cargo test --locked`,
   and (when required) `cargo build --locked --offline` against vendored host
   crates. Report missing platform features (overlays/`inFront`/`below`, mouse
   input, `Element.Region`) as issues rather than working around them.

## Standard library

The functions an Elm or Roc programmer reaches for first. The value a
function works on is its last argument, so they fit `|>` and partial
application.

@@stdlib@@

## Cookbook

### Read a file given on the command line, solve, print

The shape of an Advent of Code solution: the example input in the file, the
real input from a file argument. (These standalone scripts live in
`examples/aoc2024/` and use the built-in `cli` platform.)

@@example aoc2024/Day01.punk@@

### A grid: `Dict (Int, Int) a`, neighbours, recursion

Written by an agent that had only this file, on the first try.

@@example aoc2024/Day10.punk@@

### Folds

@@example fold.punk@@

### Elm's names

@@example elm.punk@@

### Standard input and files

@@example platform/io.punk@@

### JSON decoders and encoders

@@example json/src/Main.punk@@

### A server: ambit's link shortener

@@example shortener/src/Main.punk@@

### The same shortener with its links in Postgres

@@example shortener-postgres/src/Main.punk@@

### A terminal app

The smallest one; `examples/library/src/Main.punk` is crossload's
library view (sorting, marking, searching), with its tests on ambit's sim.

@@example counter/src/Main.punk@@

### Extensible records across modules

`Records.punk` exports read and update functions over extensible records.

@@example cookbook/extensible-records/src/Records.punk@@

`Main.punk` imports them and calls them on two record types with different extra fields, preserving those fields across updates.

@@example cookbook/extensible-records/src/Main.punk@@

## Style

Use `punk fmt` for layout and annotate top-level functions. The following
checks help a reader find the code that governs a behavior and follow it.

`punk fmt` uses Elm-style spacing between declarations and gives definitions
and case branches their own indented bodies. An annotation stays with its
definition, and imports stay together.

Use Elm's names where they exist, such as `List.filter`, `String.split`
and `Maybe`. Use `List.*` or `fold` for iteration, and return a `Result`
with meaningful error tags for recoverable failures.

### Organize modules around domain types

Keep a domain type with the operations that understand it. Expose the type
and the operations callers need. Qualify calls such as `Activity.encode` so
the reader can find them. Keep codec tests with the type. Give distinct wire
shapes distinct names, such as `decodeCreateInput` for a request body.

`Activity.punk` owns a type and an encoder and decoder for its JSON shape.

@@example activity-codec/src/Activity.punk@@

The app imports `Activity` (json comes with punk, so `punk.toml` needs no `[packages]`). Run `punk test` on
the app so the module's package imports resolve in the app's context.

### Design a package API

List modules in `[package].exposes` when callers should import them directly. Use
each module's `exposing` list to make its types and operations discoverable.
Document inputs, errors and the behavior callers can rely on, and keep
implementation helpers private where the module boundaries allow it.
Use `{-| … -}` comments before the public declarations and `punk docs`
to generate the API page from the package's exposed modules.

Keep a reusable package independent of the consumer's platform. Let the
app acquire values such as the current time and pass them into pure
functions. Keep a test app that imports the library through `main.roc`.
Call the public functions in `expect`s so the tests cover the same exports
and import paths a consumer uses.

Bundle a new package with `punk bundle --output-dir dist src/main.roc`
after creating `dist/`. The release workflow does this on a tag. Keep
vendored dependencies under the package's source directory so the bundle
can keep their paths. An app names the resulting `<hash>.tar.zst` by its
HTTPS URL, and the hash pins its exact contents. Use only packages the
project owner approved.

### Make each step visible

Show the main steps of a successful operation at one indentation level.
Use a local name or a helper when it describes a meaningful step. Use a
`case` to keep distinct decisions visible, and `Result.map` and
`Result.mapError` for pure transformations of a result.

This version combines success and error handling with decoding and encoding
in one `case`.

```punk
normalize : Str -> Result Str Str
normalize payload =
    case D.decodeString Activity.decode payload of
        Ok activity ->
            Ok (E.encode 0 (Activity.encode activity))

        Err problem ->
            Err (D.errorToString problem)
```

The example app puts the transformations in a pipeline. Its `main!` reads
and writes, and its pure `normalize` function can be tested with a string.

@@example activity-codec/src/Main.punk@@

In a server, keep routing, validation, query construction and response
encoding pure. Read the clock, generate IDs, run queries and log in the
handler or focused `!` helpers. Pass acquired values into pure functions
when it lets tests supply their own inputs. Keep the order of effects and
the start and end of a transaction easy to see. Prefer `try` when an error
should stop the whole operation and be handled by the caller.

### Lay out a multi-file server

For a small server, keep the punk sources in `src/` and the Rust host and
HTTP integration tests in `.punk/host/`. Sibling modules keep the paths short.
Start with modules that have a clear responsibility, then split further
when it helps explain what the app does. For example, an activity feed can
use this layout.

```text
src/
    Activities.punk  HTTP entry point, routing and table declarations
    Activity.punk    Activity type, validation and codecs
    JsonFields.punk  Shared JSON field checks
    schema.sql       Generated migrations
.punk/host/
    build.rs         Builds src/Activities.punk
    src/             Rust host and capability wiring
    tests/           HTTP integration tests
```

Keep `schema.sql` beside the app entry point. Model the storage row
separately when it differs from the domain or wire shape. A table can use a
local row alias or an exposed, storable record alias from another module.
Set `[app].main` in `punk.toml` to the entry point. The host builds that
file when you use a project command. A Postgres host reads the schema
beside it.

```sh
punk fmt --check src/*.punk
punk check --json src/Activities.punk
punk test src/Activities.punk
punk check --schema src/Activities.punk
punk test
```

Set `PUNK_TEST_POSTGRES` when running the Postgres specs.
`punk check --schema` can write a migration. After a style-only refactor,
check that it reports the schema is up to date and keep the HTTP behavior,
error mapping and effect order covered by the existing tests.

On v0.1.3, use lowercase `json.*` when importing the JSON package from a
sibling module and keep a table's row alias in the file that declares the
table. The codec example uses the current compiler's `Json.*` syntax.
