# @app@

A library in [punk-lang](https://github.com/eelcoh/punk). `punk.toml` lists
the public modules (`exposes` under `[package]`) and the packages the library
uses (`[packages]`, by path or URL). `main.roc` is the header Roc reads:
`punk check --schema punk.toml` writes it from `punk.toml`, and a check
fails while the two differ (P502), so change `punk.toml`, not `main.roc`.
`Greeting.punk` is the starter module, and `test/PackageTest.punk` imports
it the way a consumer does.

```
punk check --schema punk.toml
punk fmt --check Greeting.punk test/PackageTest.punk
punk check --json test/PackageTest.punk
punk test test/PackageTest.punk
```

For an app beside the `@app@/` checkout, add the package manifest under
a name to `[packages]` in the app's `punk.toml` (`Library = "@app@/main.roc"`),
or to the header of a program in one file, and import the module through
that name.

```
app [main!] { Platform: platform "cli", Library: "@app@/main.roc" }

import Library.Greeting
import Platform.Stdout

main! : () => {}
main! () =
    Stdout.line! (Greeting.forName "world")
```

The path is relative to the app file. The library receives data from the
app, which holds the platform capabilities. `AGENTS.md` links to the
package style guidance.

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

To compare two versions or bundles directly: `punk diff v1.0.0 .`. To bundle by
hand: `punk bundle --output-dir dist main.roc`.
