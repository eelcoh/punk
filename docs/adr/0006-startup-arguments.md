# ADR 0006: Pass startup arguments as a list of strings

**Status** Accepted

## Context

The CLI and server platforms need to accept process arguments
([issue #134](https://github.com/eelcoh/punk/issues/134)). Arguments are fixed
when the program starts. A platform effect for reading them hides a value that
the host can pass directly to the program.

## Decision

The launcher and host preserve argument boundaries and order, including empty
arguments, repeated flags and literal `--` tokens. The first `--` in
`punk run -- ARGS...` belongs to the launcher. Every token after it belongs
to the app. A CLI host passes those tokens as `List Str` to `main!`, without
the executable name.

```elm
main! : List Str => {}
```

In servers, `Config.arguments : Config.Decoder (List Str)` makes the list
available to the startup settings decoder. An app can combine it with its
allowlisted environment settings and pass the resulting typed settings to
`handle!`. `Config.decodeWithArgs` accepts explicit inputs for pure tests.

Applications parse arguments in punk. The host gives `["--name", "Ada"]`
for `punk run -- --name Ada`. It gives `["--name=Ada"]` for the
equals form. An app can recognize either spelling and decode its arguments
into a typed record, returning a `Result` when the arguments may be invalid.
A reusable parser can be a punk package.

## Alternatives

- **Pass key/value pairs.** Useful when the caller already knows which values
  have names. A host would have to infer whether `--verbose Ada` contains a
  switch and a positional name or an option with a value. A dictionary would
  also discard order and repeated keys.
- **Parse in the host.** A shared grammar and an app-provided option schema
  could give consistent validation and help before entering the app. It would
  also couple application options to a host interface. Parsing in punk lets
  the app choose its grammar and test it as an ordinary pure function.
- **Wrap the list in `Args` or a startup record.** A distinct type can carry
  a contract of its own. A record is useful when there are several startup
  values. A single raw list needs neither layer.

## Consequences

- CLI apps migrate to `main! args`, or `main! _` when they ignore arguments.
  Update any `main!` type annotation to take `List Str` and use the parameter
  in place of `Arg.list! ()`.
- Existing server settings decoders retain their behavior. A server using
  arguments needs a host that captures them with
  `Settings::from_process(SETTINGS)?`. A host that supplies only environment
  settings gives the decoder an empty argument list.
- The example accepts both a positional name and `--name NAME`. Those are
  choices made by the example's parser.
