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

import Library.Greeting as Greeting
import Platform.Stdout as Stdout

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

Semantic versioning is enforced by the compiler (starting at `1.0.0`): `punk diff`
shows the public API change from a previous version (`PATCH`, `MINOR` or `MAJOR`),
and `punk bump` sets `version` in `punk.toml` from the last `v*` release tag:

```
punk bump
git commit -am "Release 1.0.0"
git tag v1.0.0 && git push origin main v1.0.0
```

`.github/workflows/release.yml` checks that the tag satisfies the API diff
(`punk bump --check`), runs the tests, bundles the package with `punk bundle`
and attaches the bundle to a GitHub release. The release notes give the URL for
`punk.toml` or the app header. The file name is the BLAKE3 hash of the bundle,
and the compiler checks it after downloading, so the URL pins exactly these
files:

```
app [main!] { Platform: platform "cli", Library: "https://github.com/<you>/@app@/releases/download/v1.0.0/<hash>.tar.zst" }
```

To compare two versions or bundles directly, run `punk diff v1.0.0 .`.
A new version is a new tag and a new URL; an app moves to it by changing
its header. For a local bundle, create `dist/` and run
`punk bundle --output-dir dist src/main.roc`. The bundle starts at the source
directory, so put vendored dependencies under `src/`. URL dependencies are
resolved by the consumer.
