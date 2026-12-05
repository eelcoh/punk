# @app@

A library in [punk-lang](https://github.com/eelcoh/punk). The `source-dir`
entry in `punk.toml` puts its modules under `src/`. The same manifest lists
the public modules (`exposes`) and dependencies (`[packages]`, by path or
URL). `punk check --schema punk.toml` generates the header `src/main.roc`
that Roc reads. The compiler checks that the header matches the manifest
(P502). `src/Greeting.punk` is the starter module, and `test/PackageTest.punk`
imports it the way a consumer does.

```
punk check --schema punk.toml
punk fmt --check src/Greeting.punk test/PackageTest.punk
punk check --json test/PackageTest.punk
punk test test/PackageTest.punk
punk docs > API.md
```

An app beside the `@app@/` checkout can declare the package in its root
`punk.toml` under `[packages]` (`Library = "@app@/src/main.roc"`) or in the
header of a single-file program.

```
app [main!] { Platform: platform "cli", Library: "@app@/src/main.roc" }

import Library.Greeting
import Platform.Stdout

main! : List Str => {}
main! _ =
    Stdout.line! (Greeting.forName "world")
```

Paths in a manifest start at its project directory. Paths in a program
header start at the program file. The library receives data from the app,
which holds the platform capabilities. `AGENTS.md` links to the package
style guidance.

`punk docs` writes Markdown from the package's public declarations and
their doc comments. Put a `{-| … -}` comment directly above a public type
or function annotation to explain its contract.

## Publish

Push a tag, and `.github/workflows/release.yml` tests the package, bundles
it with `punk bundle` and attaches the bundle to a GitHub release:

```
git tag v0.1.0 && git push origin v0.1.0
```

The release notes give the URL for `punk.toml` or the app header. The file name is the
BLAKE3 hash of the bundle, and the compiler checks it after downloading, so
the URL pins exactly these files:

```
app [main!] { Platform: platform "cli", Library: "https://github.com/<you>/@app@/releases/download/v0.1.0/<hash>.tar.zst" }
```

A new version is a new tag and a new URL; an app moves to it by changing
its header. For a local bundle, create `dist/` and run
`punk bundle --output-dir dist src/main.roc`. The bundle starts at the source
directory, so put vendored dependencies under `src/`. URL dependencies are
resolved by the consumer.
