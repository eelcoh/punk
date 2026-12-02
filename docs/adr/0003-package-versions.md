# ADR 0003: Package Versions, Enforced Semver and a Git Index

- **Status**: Proposed (tracked in [#109](https://github.com/eelcoh/punk/issues/109), [#110](https://github.com/eelcoh/punk/issues/110), [#111](https://github.com/eelcoh/punk/issues/111), [#112](https://github.com/eelcoh/punk/issues/112), [#113](https://github.com/eelcoh/punk/issues/113); builds on the research in [#56](https://github.com/eelcoh/punk/issues/56))
- **Context**: J4 (packages, [#29](https://github.com/eelcoh/punk/issues/29), [#72](https://github.com/eelcoh/punk/issues/72)), K2 (supply chain, docs/security.md T8), [ADR 0002](0002-compiler-review-brief.md) (`punk review`)

## Context

What exists today:

- A package is a folder with `[package] exposes = [...]` and `[packages]` in `punk.toml` ([#86](https://github.com/eelcoh/punk/pull/86)).
- `punk bundle` packs it into `<hash>.tar.zst`, named after the BLAKE3 hash of the archive; the workflow from `punk new package` attaches it to a GitHub release on a tag ([#72](https://github.com/eelcoh/punk/pull/72)).
- An app or package depends on a bundle by **exact URL**; the compiler downloads it and checks the hash. This is Roc's mechanism, unchanged.

What is missing:

1. **No versions.** A new release is a new URL. Nothing tells an app author whether moving to it can break their build.
2. **No sharing.** A package that needs another package must vendor it (punk-jwt carries a copy of json). Two packages can't share one version of a library.
3. **No discovery.** There is no place that lists packages and their versions.
4. **No allowlist.** Any URL with a hash is accepted, though the roadmap says Roc packages come only from an approved list (docs/security.md, T8).

punk's claim is "if it compiles, it runs" and "a human can review what agents change". For dependencies that means: an upgrade that compiles is safe at the type level, and a reviewer sees which APIs changed.

## Options Considered

### Versioning

- **A. Keep URLs only (status quo).** Simple and content-pinned, but answers none of 1-4.
- **B. Semver by convention (npm, Cargo).** Authors pick the number. Breaking changes slip into minor releases; agents writing packages make this worse, not better.
- **C. Semver enforced by the compiler (Elm) (chosen).** The compiler diffs the public API of the new release against the previous one and decides the minimum bump. punk already requires annotations on everything a module exposes (P201), so the API is known without inference, and `punk review` (ADR 0002) already extracts module APIs.

### Dependency resolution

- **A. Exact versions everywhere.** No resolver needed, but two packages that need `json` 1.2 and 1.3 can't be used together.
- **B. Ranges, several versions of a package side by side (npm).** Never conflicts, but types from two copies of one package don't match, and the dependency tree grows unseen.
- **C. Ranges in packages, exact versions in apps, one version per package per app, a lockfile (Elm + Cargo's lock) (chosen).**

### Discovery and trust

- **A. A hosted registry (crates.io, npm).** Search, accounts, uploads: a service to run and secure, more than punk needs now.
- **B. URLs only, no index.** No way to list versions, so no ranges.
- **C. A static index in a git repository (chosen).** One JSON file per package; publishing is a pull request; the index's CI checks it. Reviewable, cheap, no server. The same index is the allowlist.

## Decision

### 1. Enforced semantic versioning ([#109](https://github.com/eelcoh/punk/issues/109))

- A package declares `version = "MAJOR.MINOR.PATCH"` under `[package]`.
- Its **public API** is what its exposed modules expose: values with their annotations, type aliases, and types, opaque (`Type`) or with constructors (`Type(..)`).
- `punk diff OLD NEW` prints the API difference and its magnitude:
  - **patch**: no API change;
  - **minor**: only additions (new module, value, type, or constructor of a new type);
  - **major**: anything removed or changed, including a changed annotation, a changed alias, a constructor added to or removed from an exposed type, or an opaque type made transparent or the reverse.
- `punk bump` sets the next version from the last published one. The release workflow fails when the tag is lower than the bump the diff requires.
- The first release is `1.0.0`; there are no special rules for `0.x` (as in Elm).
- The API extraction is shared with `punk review`, not written twice.

Semver only speaks about types. A behaviour change with the same types is a patch; the hash still pins exactly which code runs.

### 2. Ranges, one resolver, and `punk.lock` ([#110](https://github.com/eelcoh/punk/issues/110))

- A package's `[packages]` names other packages with a range within one major version: `Json = { package = "eelcoh/punk-json", version = "1.2.0 <= v < 2.0.0" }`.
- An app names exact versions.
- The resolver picks **one version of each package** for the whole app: the newest that fits every range. A conflict is an error that names the ranges that disagree.
- `punk.lock` (checked in) lists every direct and transitive package with name, version, URL and BLAKE3 hash. Builds read only the lockfile; `punk install` and `punk upgrade` change it.
- The locked URL and hash are what goes into the header Roc reads. Pinning by content stays the source of truth; versions are a layer above it.
- `punk review` shows lockfile changes with the `punk diff` of each upgraded package.

Direct URL dependencies (`Name = "https://.../<hash>.tar.zst"`) keep working, subject to the allowlist below.

### 3. An index in a git repository ([#111](https://github.com/eelcoh/punk/issues/111))

- One JSON file per package, per version: bundle URL, hash, dependencies with ranges, and the API summary from `punk diff`.
- Publishing is a pull request to the index repository, which the release workflow can open. The index's CI downloads the bundle, checks the hash, checks the version against the API diff, and runs the package's tests.
- `punk install`/`upgrade` read the index at a pinned commit; a build from `punk.lock` needs no index.
- Because content is pinned by hash, a compromised index can offer bad new versions but can't change a locked one.

### 4. The index is the allowlist ([#112](https://github.com/eelcoh/punk/issues/112))

- By default packages resolve only from the curated punk index. Extra indexes are listed in `punk.toml`, so trusting one is a visible, reviewable change.
- A direct URL that no trusted index lists is a compiler error (a new P5xx rule), unless the app allows it explicitly in `punk.toml`.
- Packages that contain Roc modules (not checked by punk's rules, see P103) are accepted only from the curated index. This keeps the roadmap decision "Roc packages only from an approved list".

### 5. json becomes a package ([#113](https://github.com/eelcoh/punk/issues/113))

json is published as `eelcoh/punk-json` 1.0.0. Apps keep `Json` without listing it, resolved to the same package, so apps and packages share one version. punk-jwt drops its vendored copy and is the first package with a range.

### Order

1 → 5 (publish only) → 2 → 3 → 4 → punk-jwt on ranges. Each step is useful alone: 1 gives reviewers API diffs even while dependencies are still URLs.

## Consequences

- **Safe upgrades within a major version**: an upgrade the resolver allows can't remove or change anything the app uses, by construction.
- **Reviewable dependencies**: a dependency change is a lockfile diff plus an API diff, and trusting a new source is a `punk.toml` diff; `punk review` shows both.
- **Supply chain**: closes the K2 gap "any package URL with a hash is accepted" (docs/security.md T8 to be updated).
- **Roc compatibility**: Roc still sees URLs with hashes; versions, ranges and the lock live only in punk's tooling. When punk leaves Roc (roadmap L), the same model carries over.
- **Cost**: a resolver, a lockfile format, an index repository with CI, and maintenance of the curated index (who reviews additions).
- **Non-goals (now)**: a hosted registry, search UI (later, possibly with [#65](https://github.com/eelcoh/punk/issues/65)), private indexes with authentication, behaviour-level compatibility checks, and package signing beyond the hash.
