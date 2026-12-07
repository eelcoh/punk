# ADR 0016: Package Source Directory (`src/` and `[package] source-dir`)

- **Status**: Accepted (2026-12-04; implemented in [#126](https://github.com/eelcoh/punk/pull/126); follows [ADR 0003](0003-package-versions.md) / [#117](https://github.com/eelcoh/punk/pull/117))
- **Context**: Tooling and project layout ([#123](https://github.com/eelcoh/punk/issues/123)), packages (roadmap J4/J5, [ADR 0003](0003-package-versions.md), [#117](https://github.com/eelcoh/punk/pull/117))

## Context

After [#124](https://github.com/eelcoh/punk/pull/124) and [#125](https://github.com/eelcoh/punk/pull/125) moved application sources into `src/` ([ADR 0015](0015-project-layout-and-commands.md)), punk-lang packages created by `punk new package` still placed their library modules (`Greeting.punk`) and generated Roc package header (`main.roc`) at the repository root alongside `punk.toml`, `test/`, `README.md`, and `AGENTS.md`.

Putting package sources under `src/` is not just a template change because of four constraints in Roc and punk's package pipeline:

1. **Roc bundles relative to `main.roc`**: `punk bundle` delegates to Roc, which expects `main.roc` at the root of the directory tree containing the exposed modules. Putting `main.roc` at the repository root while modules live in `src/` breaks Roc's module discovery and would leak non-source files or a `src/` prefix into the published archive.
2. **Relative dependency paths in `punk.toml`**: Users write local package dependencies in `[packages]` relative to `punk.toml` (the project root), whereas a generated `src/main.roc` sits one or more directories deeper and Roc resolves its package paths relative to `main.roc`.
3. **Bundled packages do not include `punk.toml`**: When a package is bundled from `src/main.roc` into a `<hash>.tar.zst` archive, `punk.toml` lives above `src/` and is absent from the extracted archive. Previously, `translate.renamePackages` relied on `punk.toml` to know which capitalized module prefixes (`import Helper.Util`) were package aliases that must be rewritten to snake_case for Roc.
4. **Compatibility with existing packages and semver tooling**: Existing root-layout packages (such as `packages/json`) and the `punk diff` / `punk bump` commands introduced in [#117](https://github.com/eelcoh/punk/pull/117) must keep working across both root and `src/` layouts, and identical modules should produce identical bundle bytes regardless of layout.

## Options considered

### A. Keep package modules and `main.roc` at the repository root

- *Pros*: Avoids path rebasing and bundled-header alias recovery; matches Roc's simplest single-directory package examples.
- *Cons*: Leaves `package` as the only `punk new` template without `src/`; clutters the package root with library modules and generated `main.roc` beside `punk.toml`, `test/`, `README.md`, and `AGENTS.md`.

### B. Hardcode `src/` for all packages without a manifest setting

- *Pros*: No new `punk.toml` field to parse or document.
- *Cons*: Breaks existing root-layout packages (including `packages/json`) and breaks `punk diff` / `punk bump` ([#117](https://github.com/eelcoh/punk/pull/117)) when comparing older root-layout git tags or bundles against newer `src/` commits.

### C. Keep `main.roc` at the repository root while placing `.punk` modules in `src/`

- *Pros*: `punk.toml` and `main.roc` stay in the same directory, avoiding path rebasing.
- *Cons*: Incompatible with Roc's module resolution and bundler, which resolve exposed modules and bundle roots relative to `main.roc`'s directory.

### D. Optional `[package].source-dir` with `src/` as the default for new packages (chosen)

- Add optional `source-dir` under `[package]` in `punk.toml` (`src/punk/capabilities.zig`), validated by `isProjectPath` as a relative path inside the project (no `..`, `.`, backslashes, NUL bytes, or empty path segments). When omitted, sources and `main.roc` stay in the manifest's directory.
- `punk new package` writes `source-dir = "src"` in `punk.toml` and places `src/Greeting.punk` and `src/main.roc` under `src/`, while keeping `punk.toml`, `test/PackageTest.punk`, `.github/workflows/release.yml`, `README.md`, and `AGENTS.md` at the root.
- `punk check --schema` (`src/punk/roc/cli.zig`, `src/punk/mod.zig`) accepts the manifest (`punk.toml`), any source module (`src/Greeting.punk`), or the header (`src/main.roc`) by walking up to the nearest `punk.toml` (`nearestManifest`), creating `<source-dir>` if needed, and writing `<source-dir>/main.roc`. Rule `P502` verifies `<source-dir>/main.roc` against `punk.toml`.
- Local relative dependency paths in `[packages]` are rebased from the project root to `source-dir` when generating `main.roc` (`platforms.appendProjectReference` via `relativeAppendPosix`); named built-ins, absolute paths, and URLs are unchanged.
- When translating a module inside a bundled archive where no `punk.toml` exists, `translate.renamePackages` falls back to reading package aliases from the nearest `main.roc` header (`readPackageHeader`), so bundled packages with dependencies translate accurately from checkouts, extracted archives, and cached URLs alike.

- *Pros*: Aligns new packages with the `src/` layout of apps; preserves full backwards compatibility with root-layout packages and [#117](https://github.com/eelcoh/punk/pull/117) semver checks; produces byte-identical bundles for identical modules in root or `src/` layouts; supports vendored/local and bundled package dependencies cleanly.
- *Cons*: Introduces one optional manifest key (`[package].source-dir`) and requires the translator to inspect `main.roc` as a fallback when `punk.toml` is outside the bundle.

## Decision

Adopt **D**: support optional `[package].source-dir` in `punk.toml` (defaulting to the manifest directory when omitted), set `source-dir = "src"` in `punk new package`, generate `main.roc` inside `source-dir` with rebased local dependency paths, and allow the translator to recover package aliases from `main.roc` when translating bundled modules without a `punk.toml`.

## Consequences

- `punk new package` matches the `src/` + `punk.toml` + `test/` structure of the rest of the toolchain, and its release workflow bundles `src/main.roc`.
- Both root-layout and `src/`-layout packages remain first-class citizens for `punk check --schema`, `punk bundle`, `punk diff`, and `punk bump` ([#117](https://github.com/eelcoh/punk/pull/117)), producing identical bundle bytes for identical modules.
- `punk.toml` stays outside the published `src/` archive; bundled modules rely on `main.roc` for dependency alias rewriting during translation.
- Later work built directly on `source-dir`: [ADR 0014](0014-nested-public-modules.md) resolves nested public modules relative to `source-dir`.
- Open follow-ups:
  - [#113](https://github.com/eelcoh/punk/issues/113): Publishing `packages/json` as its own versioned package (currently still root-layout inside the repository; can adopt `source-dir = "src"` when published independently).
  - [#110](https://github.com/eelcoh/punk/issues/110), [#111](https://github.com/eelcoh/punk/issues/111), [#112](https://github.com/eelcoh/punk/issues/112): Remaining [ADR 0003](0003-package-versions.md) package ecosystem steps (transitive resolver and `punk.lock`, git package index, and trusted-package allowlist).
