# ADR 0035: Module Conventions and Built-in Constraints Instead of Type Classes

- **Status**: Accepted (2026-12-28)
- **Context**: Eelco's comparison of Haskell, Rust, Elm, Roc and Clojure (2026-12-28) and the compromise it ended with; [#207](https://github.com/eelcoh/punk/issues/207) (ordering on text)
- **Related**: [ADR 0021](0021-keep-roc-as-backend.md) (what the shadow checker's types may decide), [ADR 0034](0034-punk-language-and-backends.md) (punk owns the language, Roc is replaceable)

## Summary

- No type classes, traits or user-defined constraints. `List.map`, `Dict.map`
  and `Set.map` are separate functions with the same name by convention.
- `Iter a` is the one lazy type for chains and conversions. It already works;
  it needs documentation and Elm names.
- A closed set of three constraints, written as in Elm by the name of the type
  variable: `number`, `equatable` and `comparable`.
- A custom type gets an order when its module exposes
  `compare : T -> T -> Order`. There is no new syntax for it.
- Equality and hashing stay structural. A type can't replace them.

The last point is narrower than the compromise, which also allowed a type its
own `Hash`. The reason is under [Equality and hashing](#equality-and-hashing).

## Context

The compromise has three parts: module conventions without a `Collection`
class, a lazy `Iter a`, and own implementations only for properties of values
such as `Ord` and `Hash`.

### What Roc does

The comparison described Roc's *abilities* (`implements [Eq, Hash]`). The Roc
that punk pins (`3971e694`) no longer has them. It has static dispatch: a
nominal type has methods in a block after its declaration, and a function asks
for them with a `where` clause. A type doesn't declare that it implements
anything; having a method with the right name and type is enough. See
`docs/langref/static-dispatch.md` in that commit.

### What punk does today

Observed with the v0.1.12 release. Since then `main` has changed the Roc pin
and one unrelated check in the translator; these programs were not rerun on
`main`.

| Program | Result |
| --- | --- |
| A custom type as a `Dict` key or `Set` member | Works. The translator writes structural `is_eq` and `to_hash` for every `type`. |
| `Set.fromList xs \|> Set.iter \|> Iter.keepIf f \|> Iter.map g \|> List.fromIter` | Works. `Iter` is not in `llms.txt`. |
| `List.sort` on a custom type, `List Str`, tuples or `List Float` | Rejected: "requires the orderRelativeTo method". |
| `List.sortBy .name`, with a `Str` field | Rejected, for the same reason. |
| `compare` and `<` on a custom type | Rejected: no `isLt` method. |
| `List.sortWith compareIds ids` | Works. |
| `add : number -> number -> number` | Rejected: `number` has no `plus` method. |
| `has : a -> List a -> Bool`, using `List.member` or `==` | Rejected: `a` has no `isEq` method. It works without the annotation. |
| A module that defines `isEq` and `toHash` for its own type | Accepted, and replaces `==` and hashing. Not documented. |

Three conclusions:

1. The usual complaint about Elm, that `UserId` can't be a `Dict` key, does not
   apply to punk. What is missing is order.
2. The larger gap is in annotations. An exposed function must have one (P201),
   and punk has no way to write the constraint. So a module can't expose a
   generic function that compares its arguments with `==`.
3. The errors name Roc's methods and `where` clauses, which punk doesn't have.

## Options considered

**A. Elm's model unchanged.** The constraints are built in and a custom type is
never `comparable`. This is the simplest option. Sorting a custom type always
takes `sortBy` or `sortWith`, and a generic function over `comparable` can't be
used with it. Eelco finds this too strict.

**B. Roc's model: any method name, any `where` clause.** It is available in the
backend at no cost. But anyone can then define a constraint, which is a type
class system without the name, and signatures get longer. It would also make
Roc's dispatch rules part of punk's contract, against ADR 0034.

**C. Declared interfaces, `type UserId = UserId Int implements [Ord]`.** This
is what the comparison suggested. It adds syntax for a set that has only one
useful member, because equality and hashing are already automatic.

**D. A closed set of constraints, with `compare` as a module convention
(chosen).** It keeps Elm's signatures and lifts the one restriction that hurts.

A `Collection` or `Mappable` class is rejected in every option. `Dict.map`
takes a key and a value, and `Set.map` needs `equatable` on its result, so one
signature would need higher-kinded types and per-type constraints.

## Decision

### Collections

Functions that do the same thing have the same name and argument order in each
module, with the collection last. Fill the gaps with Elm's names and types:
`Set.filter`, `Dict.filter : (k -> v -> Bool) -> Dict k v -> Dict k v`,
`Iter.filter` and `Iter.take`. The existing Roc-derived names keep working.

### `Iter`

Document `Iter` in `llms.txt` with `iter` and `fromIter` for `List`, `Dict` and
`Set`. `Iter` is explicit laziness, which ADR 0034 allows; lists stay strict.
Convert with a named function such as `Set.fromIter`. `Iter.collect` chooses its
result from the expected type, so it is left out of the documentation.

Plain `List.map` and `List.filter` remain the default style. No claim is made
that `Iter` is faster; that has not been measured.

### Constraints

| Variable | Accepts |
| --- | --- |
| `number` | `Int`, `Float`, `Dec` and the sized numbers |
| `equatable` | every type without a function in it |
| `comparable` | numbers and custom types with a `compare`; `Str`, tuples and lists in step 3 below |

```punk
unique : List equatable -> List equatable
unique xs =
    Set.toList (Set.fromList xs)


largest : comparable -> comparable -> comparable
largest a b =
    if a > b then a else b
```

- As in Elm, a suffix makes a second variable: `comparable1`, `equatable2`.
- The three are nested: every `number` is `comparable`, and every `comparable`
  is `equatable`. A variable therefore never needs two constraints; write the
  narrowest one. A function that adds and compares takes `number`, and one that
  uses `<` and `==` takes `comparable`.
- `equatable` is new compared to Elm. Elm accepts `==` on every type and
  crashes on functions. punk rejects that while compiling, so the signature
  should say it. It also lets `punk diff` see that a package now asks for more.
- A plain `a` that is compared remains an error. The message says to write
  `equatable` or `comparable`.
- There is no `appendable`, so there is no `compappend` either. Elm needs that
  name because `comparable` and `appendable` overlap without one containing the
  other, and a variable can't have two constraints. In punk, write the type
  that is appended: `List comparable -> List comparable -> List comparable`.
- The set is closed. Adding a constraint takes an ADR. One that doesn't fit in
  the nesting would also need a way to write two constraints on a variable.

### Order of a custom type

A custom type is `comparable` when the module that defines it exposes
`compare` with the type `T -> T -> Order`:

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
`List.maximum` and `List.minimum` then use it.

- **No automatic order.** Sorting by the order of the constructors would change
  behaviour when someone moves a line. A type without `compare` is not
  comparable, and the error says how to add it.
- **Only in the type's module, and only when exposed.** There is one place to
  look, and no second implementation elsewhere. A module has one `compare`, so
  it gives an order to one type.
- **Another order is an ordinary function.** Use `List.sortBy` or
  `List.sortWith`, for example to sort descending.
- **`Basics.compare` becomes a valid name.** Today it is P702. Inside such a
  module `compare` means the module's own function.
- `compare` must be a total order. The compiler doesn't check this. A wrong one
  gives a wrong sort, but can't damage a `Dict` or `Set`: those use equality
  and hashing.
- A type with parameters, such as `Tree comparable`, is left for later.

Programs that compile today keep their meaning: these uses are rejected now.

### Equality and hashing

`==` compares structure, and hashing follows it. Defining `isEq` or `toHash` in
a module becomes a P-code error.

- With an own `isEq`, two equal values can still behave differently, and a
  reader can't see that at the `==`.
- `isEq` and `toHash` have to agree. If they don't, a `Dict` loses keys, and
  the compiler can't check it.
- The usual reason has a better answer. For an email address that ignores
  case, keep the constructor private and lower the case in `Email.fromString`.
  Equality, hashing, JSON and the database then agree.

This closes an undocumented path. No punk file in this repository uses it.

## Steps

1. **Names and docs.** `Iter` in the reference, the missing Elm names, and
   `List.sort` and `List.sortBy` through punk's `compare`, so that they accept
   `Float` (`List.maximum` already does).
2. **Constraints and `compare`.** The translator writes a `where` clause for
   each constrained variable and the comparison methods for a type with a
   `compare`. This follows from the syntax and the resolved names. It needs no
   inferred types, so it stays within ADR 0021's amendment. The error messages
   and the `isEq`/`toHash` error belong here.
3. **`Str`, tuples and lists as `comparable`.** Roc gives these no order, and
   punk can't add a method to them from outside. This needs either types that
   choose the implementation, which ADR 0021's amendment doesn't allow yet, or
   a patch in the Roc fork. It gets its own decision. Until then
   `String.compare` with `List.sortWith` remains the way to sort by text.

Step 2 was tried by hand in Roc source, compiled with v0.1.12: a type whose
methods call its own `compare`, and functions with `where` clauses for the
three constraints, called with `I64`, `F64`, `Str` (equality only), records and
that type. All gave the expected result. The same constraint with `Str` or a
tuple for order was rejected, which is why step 3 is separate.

## Consequences

- **The checker.** punk's shadow checker already treats `number` as a flag on a
  type variable. `equatable` and `comparable` are two more flags, plus a lookup
  of `compare` in the module of a type. There is no instance search and there
  are no higher-kinded types. Its prelude now gives `compare` the type
  `a -> a -> Order`, which accepts more than Roc does; that becomes
  `comparable`.
- **The backend.** The contract is stated in punk's terms. Roc gets methods and
  `where` clauses. A Rust backend could use trait bounds, and an own backend
  could specialize each function. Neither has been tried.
- **Limits.** Nobody can write their own constraint. A function that needs
  other behaviour takes a function, or a record of functions, as an argument.
- **Floats.** `NaN` is not equal to itself and has no place in an order. This
  ADR doesn't change that; [#47](https://github.com/eelcoh/punk/issues/47)
  covers it.
- **Documentation.** Each step updates `llms.txt`, the skills, the examples and
  the changelog.

Eelco accepted this ADR on 2026-12-28, including the rule on equality and
hashing. Steps 1 and 2 get their own issues; step 3 waits for its own decision.
