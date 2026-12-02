# For agents working on this package

This is a [punk-lang](https://github.com/eelcoh/punk) library. Read the
language reference at `~/.punk/current/share/punk/llms.txt` (or
`src/punk/llms.txt` in the punk repository). See **Style → Design a package
API** for module exports, effects and tests.

`punk.toml` lists the package's semantic `version` (starting at `1.0.0`), its
public modules (`exposes` under `[package]`), and the packages this one uses
(`[packages]`, by path or URL). `main.roc` is made from it: after a change to
`punk.toml`, run `punk check --schema punk.toml`, and never edit `main.roc` by
hand (a check fails while they differ, P502). `test/PackageTest.punk` imports
the modules through `main.roc`. Use this app to check and test the package, and
`punk diff` / `punk bump` to inspect API changes and compute the next release
version.

```
punk check --schema punk.toml
punk fmt Greeting.punk test/PackageTest.punk
punk check --json test/PackageTest.punk
punk test test/PackageTest.punk
punk bump --dry-run
```

The skill `punk-check-loop` explains the error codes.
