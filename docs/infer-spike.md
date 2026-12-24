# Spike: punk's own type inference, in shadow (#355)

Status: spike report, December 2026. No ADR: nothing here changes what the
translator writes. Using the checker for anything needs an ADR that amends
ADR 0021.

## Question

Can punk infer types itself, in front of Roc, well enough to make
currying real and to report type errors in its own terms? What does that
cost?

## What was built

- `src/punk/infer.zig` (about 1,900 lines with tests) is a Hindley-Milner
  checker over punk's own AST. It follows Elm's rules: curried functions,
  extensible records (row unification), `number` variables, custom types
  and aliases, and rigid type variables in annotations. Top-level
  definitions are generalized in dependency order: Tarjan's algorithm
  groups mutually recursive definitions. A definition with an annotation
  is checked from its parameters inward, so an error points into the body,
  as in Elm. The checker imports nothing of Roc's compiler.
- Types come from:
  - the module itself;
  - the punk modules it imports, through their interfaces (ADR 0029
    section 3);
  - Roc's `Builtin.roc`, put in punk's argument order from `stdlib.zig`;
  - the platform's `.roc` modules. Their arguments are rotated the way the
    translator's `boundaryOrder` rotates them, and a pure `() -> a` is a
    value;
  - a small prelude (`src/punk/infer_prelude.zig`) for punk's own helpers
    (`List.head`, `String.fromInt`, `Maybe.*`) and Elm's basics.

  A name that none of these know gets a fresh type variable and is counted
  as unknown, so the checker never guesses a type.
- `punk-project <compiler> infer FILE...` prints one JSON verdict per
  file. The command is an experiment: its output format may change.
- `test/infer-shadow.py` runs in CI (`test/ci.sh compiler`). Every program
  in the repository builds with Roc, so the checker must find nothing in
  any of them, except in the files listed in `test/infer/known.txt`. The
  twelve programs in `test/infer/fail/` each have one type error, and the
  checker must find it.

## Measurements

The corpus is every `.punk` file in the repository except the golden,
fuzz and must-fail inputs: 70 files, 11,217 lines.

| | |
| --- | --- |
| Programs Roc accepts that the checker also accepts | 67 of 70 |
| Differences, all explained (below) | 3 |
| Must-fail programs where the checker finds the error | 12 of 12 |
| Names with a known type | 81.0% (5,713 of 7,055) |
| Check time, whole corpus, Debug build | 3.7 s (about 50 ms per file, mostly loading `Builtin.roc` into a fresh checker for each file; the file is read once) |
| Code | `infer.zig` 1,863 lines, prelude 142, CLI 169 |

### The three differences

(`View` was removed in v0.1.11, so the last one is gone.)

All three are rewrites that the translator makes and the checker doesn't
know about. None is a bug in either.

| File | Why |
| --- | --- |
| `examples/notes`, `examples/tutorial/notes-users` | `Db.runAs! user query`: the translator turns the user record into the transaction's settings (`List (Str, Str)`). |
| `test/ui/view-deprecated` | The deprecated `View` shim (P601): the translator maps `View` to `View.Of`. |

### What is still unknown

Most of the 19% of names without a type fall into these groups:

- **The JSON package's modules** (`Json.Decode as D`, `Json.Encode as E`).
  These are punk modules, but the CLI doesn't resolve the bundled
  package's folder yet.
- **The `Element` modules of the UI layer**, which are copied into a
  platform at build time.
- **Tags of Roc's structural tag unions** (`Get`, `PgErr`, `FileErr`), and
  open or closed tag unions in punk annotations (`(Red | Green | ..)`).
  The checker has no structural tag unions. This is the largest piece of
  real type-system work left.
- **Query functions the translator compiles itself** (`Db.filter`,
  `Db.all`).
- **Tuple fields** (`.0`).

## Error messages: punk's checker and Roc

The same twelve programs, with the first line of each message.

| Program | Roc (through punk check) | Shadow checker |
| --- | --- | --- |
| `1 + "two"` | This string literal is being used where a non-string type is needed. | both sides of + have one type: expected number, found Str |
| `user.email`, no such field | This record does not have a field named email. (with "did you mean") | the value has no field email: expected { a \| email : b }, found { name : Str } |
| result of `Int -> Str` is `n * 2` | This expression is used in an unexpected way. | the result doesn't fit the annotation: expected Str, found I64 |
| `if` branches Str and number | This number is being used where a non-number type is needed. | the branches of an if have one type: expected Str, found number |
| `case` branches Str and Bool | The second branch of this match does not match the previous branch. | the branches of a case have one type: expected Str, found Bool |
| `[ 1, "two", 3 ]` | This string literal must have the same type as a number literal... | the items of a list have one type: expected number, found Str |
| `List.map String.fromInt [ "a" ]` | This string literal is being used where a non-string type is needed. | argument 2 of List.map: expected List I64, found List Str |
| `inc 1 2` | This value is not a function, but it was given 1 argument. | inc is given 2 arguments, but its type is I64 -> I64 |
| `List.head xs + 1` | I'm having trouble with this **bool** operation. Both sides of **and** must be Bool values... (wrong) | + takes numbers: expected number, found Maybe I64 |
| `Circle "big"`, `Circle Float` | This string literal is being used where a non-string type is needed. | argument 1 of Circle: expected F64, found Str |
| `{ p \| z = 1 }` | This record does not have a field named z. | the record update sets fields the record has: expected { a \| z : number }, found { x : I64, y : I64 } |
| `List.filter (fn x = x // 2)` | This use needs a number in the definition it uses to have a non-number type. | argument 1 of List.filter: expected number -> Bool, found number -> number |

The checker speaks punk: `Maybe I64` rather than `Try(...)`, and it
counts arguments the way punk writes them. Roc is better where it gives
hints ("the most similar fields are"). Its `List.head xs + 1` message is
wrong, because punk's `+` reaches Roc through a rewrite. The checker's
wording is plain but not yet Elm's quality. Better wording is message
work, not inference work.

## The four cases

`infer.zig`'s test "the four cases of #355 have types" shows that the
checker types all four. Today the translator writes the following, and
Roc rejects it:

```roc
add = |a, b| a + b
setters = [Set("a"), Set("b")]
ops = { combine: |a, b| a + b }
List.map([1, 2, 3], add)              # expects 1 argument but got 2
ops.combine(1, 2)                     # read as a method call
```

With known types, the translator could write each case correctly:

1. **`List.map add [1, 2, 3]`, with `add : Int -> Int -> Int`.** At that
   argument, `List.map` wants `a -> b` and gets `I64 -> I64 -> I64`, so
   `b` is `I64 -> I64`. The translator knows that `add` takes two
   arguments in Roc, but its place takes a function of one. So it writes
   a curried closure: `List.map([1, 2, 3], |x| |y| add(x, y))`. The rule
   is general: a function of Roc arity n, used as a value where the type
   asks for a function of fewer parameters, is wrapped one parameter at a
   time.
2. **`Just makeUser |> andMap (Just "Ann") |> andMap (Just 7)`.** The same
   rule wraps `makeUser` (arity 2, used as a value):
   `Just(|n| |a| makeUser(n, a))`. Inside `andMap`, `f` has type
   `a -> b` with `b` a function. A call with more arguments than the
   type's first arrow takes is written one argument at a time: `f(x)(y)`.
   Today the translator writes `f(x, y)` for every local function, so this
   is the change that needs types most.
3. **`[ Set "a", Set "b" ] : List (Int -> Msg)`, with `Set Str Int`.** The
   tag takes two values and gets one. The translator knows the arity of
   the module's own tags (`tag_arity`), so this one needs no types. A tag
   applied to fewer values than it takes should become a closure, as a
   tag passed as a function already does:
   `[|x| Set("a", x), |x| Set("b", x)]`. Types only confirm it.
4. **`ops.combine 1 2`.** Roc reads `ops.combine(1, 2)` as static
   dispatch on `ops`. A field that is called is always a function in punk
   (punk has no methods), so the translator can write
   `(ops.combine)(1, 2)` without types. With types it knows the field's
   arity, and it can curry a call with fewer arguments as in case 2.

So cases 3 and 4 need only small translator fixes, which can be done now.
Cases 1 and 2 need types at the place of use, which is what the checker
gives.

## Limits found

- **Structural tag unions.** Open and closed unions, in punk annotations
  and in Roc's signatures (`Try(a, [OutOfBounds])`), are fresh variables
  today. Full checking needs row-polymorphic variants, which is the same
  technique as records.
- **Effects.** `=>` and `->` unify. Checking that an effect runs only
  where one is allowed (`!` names) stays with Roc and punk's own rules.
- **Translator rewrites** (`Db.runAs!`, queries, `View`) need their own
  typing rules, or the checker must run after them.
- **Type identity across modules.** A Roc type is known by its module
  (`HttpCore.Request`, `HttpClient.Request`); a bare name that two
  platform modules define is left unknown rather than guessed. A punk
  type is still known by its last name
  (`Types.Model` is `Model`), so two different `Model`s in a split
  program can unify. A real version needs resolved symbols, from ADR 0029
  step d. Follow-up: once step d lands, add the conformance check's split
  variants as a second corpus for the shadow run.
- **Cost per file.** Each file gets a fresh checker that loads
  `Builtin.roc` again. Loading it once per process, and copying the
  builtin environment into each checker, keeps the CI cost flat as the
  corpus grows.

## Recommendation

**Keep it in shadow, and let it lead in one narrow place once an ADR says
so.**

- The shadow run stays in CI. It costs a few seconds, and every new
  difference is either a checker bug or a translator rewrite worth
  knowing about.
- Fix cases 3 and 4 in the translator now. They need no types. (These
  are follow-up issues, not part of this spike.)
- Write an ADR that amends ADR 0021, for one step: the translator uses the
  checker's types for arity alone (cases 1 and 2: wrapping a function
  passed as a value, and calling a function-typed value one argument at a
  time). Roc stays the backend and the final type checker. The ADR's
  condition is that the shadow run agrees on the whole corpus, with
  structural tag unions and the JSON package typed, before the checker
  may change any output.
- Error messages stay Roc's until the checker covers nearly every name.
  Then a second ADR can let punk report type errors first, in Elm's style.

#215 gets this outcome.
