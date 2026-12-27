# Try an expression: `punk repl`

`punk repl` evaluates punk as you type it. Use it to find out what a
function gives before you put it in a file, or to try an idea without a
project around it.

```
$ punk repl
punk repl. :help for help, :quit to leave.
> String.split "," "a,b,c"
[ "a", "b", "c" ] : List Str
> List.map (fn x -> x * 2) [ 1, 2, 3 ]
[ 2.0, 4.0, 6.0 ] : List Dec
```

Each answer is a value and its type, both written in punk. A number without
an annotation is a `Dec` in the REPL, so `2` prints as `2.0`. Annotate it to
get integer arithmetic, as in a program:

```
> three : Int
| three = 3
|
three : Int
> three * 2
6 : Int
```

## Definitions stay

A definition is kept for the next entries: values, functions with their
annotation, and `type` and `type alias` declarations.

```
> type Shape = Circle Float | Square Float
type Shape
> area shape =
|     case shape of
|         Circle r ->
|             3.14 * r * r
|
|         Square s ->
|             s * s
|
area : Shape -> Dec
> area (Square 3)
9.0 : Dec
```

An entry goes on while it is open, and the prompt shows `|`: after a line
that ends in `=`, `->` or `of`, inside a bracket, or after an annotation
that still needs its definition. An empty line ends it. Pasted code works
the same way.

Defining a name again replaces the earlier definition. The definitions
after it are checked again, so `g = f 1` uses the new `f`. A definition
that no longer checks is dropped, and the REPL names it.

## Errors are `punk check`'s

The REPL checks an entry the way `punk check` checks a file, and its errors
read the same. They point into the entry: `repl:1:8` is line 1, column 8 of
what you typed.

```
> double : Int -> Int
| double n = n * 2
|
double : Int -> Int
> double "a"
-- Type Mismatch -- repl:1:8

This string literal is being used where a non-string type is needed.

1 │ double "a"
  │        ^^^

The type was determined to be:

    Int
```

## In a project

In a folder with a `punk.toml`, or below one, an entry can import the
project's modules, as its own modules do:

```
> import Math
> Math.double 21
42 : Int
```

At the start the REPL says how many modules it loaded. A module that
imports the platform, directly or through another module, is left out,
and named: its code needs the host, which the REPL doesn't run.

After you change a module in your editor, `:reload` reads the modules
again and checks the session against them.

## Commands

| Command | What it does |
|---|---|
| `:type EXPR`, `:t EXPR` | The type of `EXPR`, without evaluating it. |
| `:reload`, `:r` | Read the project's modules again, and re-check the definitions. |
| `:reset` | Forget every definition. |
| `:help` | The commands. |
| `:quit`, `:q`, Ctrl-D | Leave. |

Ctrl-C stops an evaluation that takes too long and keeps your definitions.
So does a limit of five seconds. At the prompt, Ctrl-C drops what you typed
of the entry.

The REPL runs pure code only. A function with effects, such as
`Stdout.line!`, belongs in an app: run it with `punk run`.
