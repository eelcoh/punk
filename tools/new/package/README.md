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
its header. To bundle by hand: `punk bundle --output-dir dist main.roc`.
