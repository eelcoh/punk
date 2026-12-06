# For agents working on this package

This is a [punk-lang](https://github.com/eelcoh/punk) library. Read the
language reference at `~/.punk/current/share/punk/llms.txt` (or
`src/punk/llms.txt` in the punk repository). See **Style → Design a package
API** for module exports, effects and tests.

Put package modules in `src/` and list the public ones in `[package].exposes`.
Paths in `[packages]` are relative to the package directory. After changing
`punk.toml`, run `punk check --schema punk.toml` to regenerate the header
`src/main.roc`. The compiler checks that the two agree (P502).
`test/PackageTest.punk` imports the modules through that header.

Use `punk diff` to inspect API changes and `punk bump` to set the next release
`version` in `punk.toml`, starting at `1.0.0`.

```
punk check --schema punk.toml
punk fmt src/Greeting.punk test/PackageTest.punk
punk check --json test/PackageTest.punk
punk test test/PackageTest.punk
punk bump --dry-run
```

The skill `punk-check-loop` explains the error codes.
