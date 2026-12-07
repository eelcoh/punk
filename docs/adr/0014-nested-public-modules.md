# ADR 0014: Nested Public Modules in punk-lang Packages

- **Status**: Accepted (2026-12-07)
- **Context**: Packages (J5, [#150](https://github.com/eelcoh/punk/issues/150)), [ADR 0003](0003-package-versions.md) (package versions and bundles), [ADR 0002](0002-compiler-review-brief.md) (`punk review` and API extraction)

## Context

A punk package declares its public modules in `punk.toml`, for example:

```toml
[package]
name = "my-library"
version = "1.0.0"
source-dir = "src"
exposes = ["Domain.Greeting", "Admin.Greeting"]
```

with source files at `src/Domain/Greeting.punk` and `src/Admin/Greeting.punk`.

Today this fails to bundle and cannot be imported by consumers:

1. **Roc interprets dotted `package [...]` entries as nested types, not nested modules.**
   `capabilities.packageMain` currently writes `package [Domain.Greeting, Admin.Greeting] {}` into `src/main.roc`. In Roc's module discovery (`eelcoh/roc` `src/compile/module_discovery.zig`), a qualified entry `Domain.Greeting` in `package [...]` selects a nested type `Greeting` inside a top-level module `Domain`, so `punk bundle` fails looking for `Domain.roc`.
2. **Roc already supports flat public aliases pointing at nested source paths.**
   A `main.roc` containing `package [Domain__Greeting] {}` and `import /Domain/Greeting as Domain__Greeting` lets Roc discover, check, and bundle `Domain/Greeting.punk` under its relative archive path without changing Roc.
3. **Consumer translation and Punk's own interface lookup break on nested package modules.**
   - Consumers write `import Library.Domain.Greeting` (or with `as DG` / `exposing (...)`). Today `translate.zig` only rewrites the package prefix (`Library` → `library`), emitting `import library.Domain.Greeting`, which Roc parses as nested type `Greeting` on flat module `Domain`.
   - Even if a consumer wrote the flat Roc alias directly, `mod.loadAt` looks for `<pkg>/Domain__Greeting.punk` rather than `<pkg>/Domain/Greeting.punk` and returns `null`. That silently drops the imported `Interface`, breaking `own_alias` rewriting (e.g., `type alias Greeting = ...` in `module Domain.Greeting`), `record_aliases`, function arities for partial application, and `exposing` checks.
   - In addition, `translate.loadImports` currently reads package paths only from an `app` header, not from an enclosing `punk.toml` or package `main.roc`, so non-app modules importing third-party packages also miss interface lookup.
4. **Package metadata parsing is duplicated across tools.**
   `docs_cli.zig` (`readPackage`), `semver.zig` (`parseMainRocExposes` / `parseMainRocDeps`), and `mod.zig` / `capabilities.zig` each parse `main.roc` separately and assume `package [...]` directly lists flat public module names.

Constraints:

- **No changes in `roc-lang/roc`** (or `eelcoh/roc`): work with how Roc's package discovery (`extractPublicSurface`) and `rocBundle` already behave.
- **Layering**: `src/punk/` stays pure `std` (shared package resolution, manifest/table parsing, `.punk` → `.roc` translation) so `zig build test`, `punk-docs`, `punk-pkg`, and `punk-review` remain independent of Roc compiler internals; Roc compiler integration stays in `src/punk/roc/`.
- **Backwards compatibility**: existing published flat bundles (without any new table) must keep resolving unchanged, and existing flat packages (`json`, `punk-jwt`) should bundle byte-identically or with zero breaking churn.
- **Future compiler (roadmap L)**: when punk moves off Roc, the public module name (`Domain.Greeting`) and source path (`Domain/Greeting.punk`) stay unchanged while the Roc binding layer disappears cleanly.

## Options considered

### A. Separate metadata file in the bundle (e.g. `punk-modules.json`)

Write a JSON/TOML sidecar file next to `main.roc` and pack it into `<hash>.tar.zst`.

- *Pros*: Standard structured file format outside Roc comments; easy to add unrelated package metadata later.
- *Cons*: `rocBundle` (`eelcoh/roc` `src/cli/main.zig`) packs only `main.roc`, transitive modules discovered by Roc's coordinator, Roc file imports (`import "..." as x : Str`), and extra paths passed explicitly on the CLI. Packing a sidecar without modifying Roc requires either wrapping `punk bundle` (so invoking `libexec/punk bundle` directly or via older scripts silently produces a broken bundle missing the table) or adding a fake Roc file-import to `main.roc`. It also introduces a second generated file inside `src/` that can drift independently from `punk.toml`.

### B. Include `punk.toml` inside the bundle

Pack the package's `punk.toml` at the root of `<hash>.tar.zst`.

- *Pros*: Reuses the existing manifest format and carries `name` and `version`.
- *Cons*: `punk.toml` sits in the repository root, outside `source-dir` (`src/`); `rocBundle` explicitly rejects any file outside `main.roc`'s directory. Moreover, `punk.toml` contains checkout-relative `source-dir` and `[packages]` paths (`../sibling/src/main.roc`) that are wrong once extracted at the bundle root.

### C. Reconstruct public names solely from Roc `import /... as ...` lines in `main.roc`

Emit `package [Domain__Greeting] {}` and `import /Domain/Greeting as Domain__Greeting` with no explicit punk table, and infer the public name by turning `/` into `.` on every `import`.

- *Pros*: Zero extra lines in `main.roc`; works with `rocBundle` out of the box.
- *Cons*: Ambiguous for hand-written Roc packages that intentionally re-export an internal file under a flat public name (e.g. `package [Parser] {}` + `import /Internal/Parsing/Parser as Parser` — the exact pattern in Roc's own tests). Reconstructing public names from Roc imports would misread such a Roc module as `Internal.Parsing.Parser` instead of `Parser`.

### D. Normalized public-module table in `main.roc` alongside Roc flat-alias bindings (chosen)

Keep `main.roc` as the single generated package entry point and carry the normalized public-module table directly inside `main.roc` whenever a package exposes any nested module.

- *Pros*:
  - **Zero changes to Roc or `release.yml`**: `main.roc` is always entry 0 of `<hash>.tar.zst` in `rocBundle`, and Roc automatically discovers and bundles every `import /<Path> as <Binding>` module under its relative `.punk` path.
  - **Flat packages stay byte-for-byte identical**: when all exposed modules are flat, `main.roc` emits no `import` lines and no table, so existing flat packages (`json`, `punk-jwt`) produce the exact same bytes and BLAKE3 bundle hashes as today.
  - **Unambiguous for Roc packages and old bundles**: the explicit `# punk-modules v1:` header distinguishes punk's normalized table from hand-written Roc `import /... as ...` aliases and from older flat bundles.
  - **One generated file, verified against `punk.toml`**: existing `P502` checks (`mod.packageProblem` and `semver.inspectPackage`) already compare `main.roc` byte-for-byte against what `punk.toml` specifies, so the table can never drift in a checkout.
  - **Human-reviewable**: the mapping is plain text right next to `package [...]` in `git diff`.
- *Cons*:
  - Stores the bundle-level table in structured `#` comments inside `main.roc` rather than a standalone JSON file. Because the grammar is tiny, versioned (`v1`), and strictly cross-checked against the Roc `package [...]` and `import` lines in the same file, this trade-off is small and reversible if punk later owns the bundle archive format directly.

## Decision

### 1. Public module names and source layout

- A package's `[package] exposes` lists qualified punk module names (e.g. `"Greeting"`, `"Domain.Greeting"`, `"Admin.Greeting"`). Each segment matches `[A-Z][A-Za-z0-9_]*`.
- Duplicate entries in `exposes` are rejected with `P502`.
- Each public module maps to a package-root-relative source path by replacing `.` with `/` and appending `.punk` (e.g. `Domain.Greeting` → `Domain/Greeting.punk`), relative to `source-dir` in a checkout and relative to the bundle root (the directory of `main.roc`) after extraction.
- The module's own header in `src/Domain/Greeting.punk` continues to accept either `module Domain.Greeting exposing (...)` or leaf `module Greeting exposing (...)` (`review.matchesModuleHeader`), and translates to a Roc type module named after its leaf segment (`Greeting := ...`).

### 2. Stable, collision-free Roc binding scheme

Each exposed module gets a flat Roc `UpperIdent` binding used in `main.roc` and in translated consumer imports:

1. **Flat modules** (no `.`): the Roc binding is the module name itself (`Greeting` → `Greeting`, `Value` → `Value`).
2. **Nested modules** (`S_1.S_2...S_k`, `k >= 2`):
   - Escape every literal `_` in each segment `S_i` as `_u`.
   - Join the escaped segments with `__`.
   - Examples:
     - `Domain.Greeting` → `Domain__Greeting`
     - `Admin.Greeting` → `Admin__Greeting`
     - `A.Util` → `A__Util`, `B.Util` → `B__Util`
     - `A_B.C` → `A_uB__C`, `A.B_C` → `A__B_uC`
     - `A_u.B` → `A_uu__B`
   - Because `_` is always escaped to `_u`, the output of segment escaping never contains `__` and never ends with `_<digits>`. The mapping is therefore strictly injective over all nested module names of any depth.
3. **Flat/nested collision safeguard**: if a package also exposes a flat module whose literal name happens to equal a nested module's encoded binding (for example, both `Domain.Greeting` and flat `Domain__Greeting`), append `_1`, `_2`, ... to the nested module's binding until it does not match any flat module name in `exposes`. Because no unescaped nested encoding ends in `_<digits>`, this cannot collide with any other nested or flat module.
4. **Roc tokenizer and parser compatibility**: verified in `eelcoh/roc` (`src/parse/tokenize.zig` `chompIdentGeneral`, `src/parse/Parser.zig` `parseExposedItemTokens` and `parseImportStatementTokens`, and `src/canonicalize/Diagnostic.zig`) that Roc's tokenizer, `package [...]`, and `import ... as ...` accept `UpperIdent`s containing `__` and `_u` (such as `Domain__Greeting` and `A_uB__C`) with no error or style diagnostic (only `$` mid-identifier and non-ASCII bytes produce tokenizer diagnostics, and canonicalization has no underscore style rule on `UpperIdent`). The implementation will add an end-to-end test bundling and importing modules that exercise both `__` and `_u` through the real `punk` compiler.

### 3. Generated `main.roc` and bundle public-module table format

- **All-flat packages** (no `.` in `exposes`): `main.roc` is unchanged byte-for-byte:

  ```roc
  package [Value, Decode, Encode] {}

  # punk check --schema writes this file from punk.toml; change that, not this.
  ```

- **Packages with at least one nested exposed module**: `main.roc` lists every exposed module's Roc binding in `package [...]` (preserving declaration order), emits one `import /<LogicalPath> as <RocBinding>` per nested module, and writes the versioned `# punk-modules v1:` table covering every exposed module in declaration order:

  ```roc
  package [Greeting, Domain__Greeting, Admin__Greeting] {}
  import /Domain/Greeting as Domain__Greeting
  import /Admin/Greeting as Admin__Greeting

  # punk-modules v1:
  #   Greeting -> Greeting.punk as Greeting
  #   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting
  #   Admin.Greeting -> Admin/Greeting.punk as Admin__Greeting
  # punk check --schema writes this file from punk.toml; change that, not this.
  ```

- **Strict parsing and validation (fail closed)**:
  - When `# punk-modules v1:` is present, every subsequent `#   <PublicName> -> <SourcePath> as <RocBinding>` entry (up to the next non-entry line) is parsed and verified:
    - `<PublicName>` is a valid module name with no duplicates;
    - `<SourcePath>` is a safe relative `.punk` path (no leading `/`, no `..`, no `\`) matching `<PublicName>` with `.` → `/`;
    - `<RocBinding>` is a valid Roc `UpperIdent` with no duplicates, matches the corresponding entry in `package [...]` in order, and for nested modules matches an `import /<stem> as <RocBinding>` line in the same `main.roc`.
    - Any mismatch or malformed entry fails closed with `P502`.
  - When `# punk-modules v1:` is absent (existing flat bundles or hand-written Roc packages):
    - Every entry in `package [...]` resolves as a flat public module (`public_name = X`, `roc_binding = X`).
    - If a hand-written Roc `main.roc` binds `import /Internal/Path as X` without `# punk-modules v1:`, `public_name` remains `X` (not `Internal.Path`) and its source target is `Internal/Path`.
    - This guarantees 100% backwards compatibility with all existing bundles and Roc packages.

### 4. One shared package-module resolver

A single pure-`std` module (`src/punk/package_modules.zig`) owns the package surface data model and resolution logic:

- `PublicModule`: `{ public_name, source_path, roc_binding }`
- `PackageSurface`: `{ modules, deps, has_table }`
- `fromManifest(allocator, manifest)` — validates `exposes`, computes normalized `source_path` and collision-free `roc_binding`.
- `parseMainRoc(allocator, src)` — parses `package [...]`, `import /... as ...`, `{ deps }`, and optional `# punk-modules v1:` with cross-validation.
- `resolveInDir(allocator, dir, reader)` — reads `punk.toml` (checkout) or `main.roc` (extracted bundle / source dir) and returns the normalized `PackageSurface`.
- `renderMainRoc(allocator, manifest)` — renders `main.roc` from the resolved `PublicModule` table.

Every tool uses this module directly, removing the duplicate `main.roc` parsers:

- `punk check --schema` (`src/punk/roc/cli.zig` → `mod.packageMain`) and `P502` drift checks (`mod.packageProblem`, `semver.inspectPackage`);
- `punk bundle` (packs `main.roc` and discovered nested `.punk` files via Roc's existing bundler);
- Compiler/translator (`mod.loadAt`, `translate.loadImports`, `translate.emitImport`);
- `punk docs` (`src/punk/docs_cli.zig`);
- `punk diff` and `punk bump` (`src/punk/semver.zig`, including `loadSubPackage` for bundled path dependencies).

### 5. Consumer imports and Punk interface lookup

In consumer code:

```punk
import Library.Domain.Greeting as DomainGreeting
import Library.Admin.Greeting as AdminGreeting
import Library.Domain.Greeting exposing (Greeting, forName)
```

1. **Package path lookup in all modules**: `translate.loadImports` resolves package specs from the `app` header, an enclosing `punk.toml` (`[packages]`), or an enclosing package `main.roc` — matching `renamePackages` so both app entrypoints and non-app modules resolve package interfaces.
2. **Interface lookup via the shared table**: `mod.loadAt` resolves the package's root directory (local path, built-in package, or URL cache directory via `reader.packageDir`), reads its `PackageSurface` via `package_modules.resolveInDir`, and looks up `imp.module` by `public_name`.
   - When found, `loadAt` loads the interface from `<pkg_root>/<source_path>` (e.g. `Domain/Greeting.punk`), restoring `own_alias` (`Greeting` → `GreetingAlias`), `record_aliases`, function arities, and `exposing` checks for nested modules.
   - `loadAt` also provides the resolved `roc_binding` to the translator.
   - If the target is a punk package (from `punk.toml` or `# punk-modules v1:`) and `imp.module` is not in its exposed `PackageSurface`, punk reports a clear error (`<Package> does not expose <Module>`) rather than emitting a broken Roc import.
3. **Same-leaf import collision**: when a file imports two modules that bind the same local name — for example `import Library.A.Util` and `import Library.B.Util`, both without `as` (so both bind `Util`) — punk reports a clear error naming both imports and suggesting `as` (for example `import Library.A.Util as AUtil`), rather than leaving the duplicate binding to Roc. Tests for the `A.Util` / `B.Util` case will cover both this error and importing both under distinct `as` aliases.
4. **Roc import emission**:
   - When `roc_binding` differs from `imp.module` (nested public module):
     - `import Library.Domain.Greeting` → `import library.Domain__Greeting as Greeting`
     - `import Library.Domain.Greeting as DG` → `import library.Domain__Greeting as DG`
     - `import Library.Domain.Greeting exposing (Greeting, forName)` → `import library.Domain__Greeting as Greeting exposing [for_name]`
     - `import Library.Domain.Greeting as DG exposing (Greeting, forName)` → `import library.Domain__Greeting as DG exposing [for_name]`
     - Notice that omitting `as` in punk still binds the leaf segment (`Greeting`), so the emitted Roc import adds `as Greeting` explicitly; otherwise Roc would bind `Domain__Greeting`.
   - When `roc_binding` equals `imp.module` (flat module): emission is unchanged (`import library.Greeting`).
5. **Intra-package nested imports (packages only)**: when a module inside a package imports another local nested module of the same package (`import Domain.Helper`), punk emits Roc's package-root path form (`import /Domain/Helper`) so nested package modules can import sibling and internal modules cleanly during compilation and `punk bundle`. Existing app behaviour for local imports is unchanged.

### 6. `punk docs`, `punk diff`, and `punk bump`

- `punk docs` uses `package_modules` for both `punk.toml` checkouts and `main.roc` bundles, emitting the same qualified headings (`## Domain.Greeting`, `## Admin.Greeting`) for both.
- `punk diff` and `punk bump` use `package_modules` for checkouts, `.tar.zst` bundles, cached URL bundles, and bundled path dependencies:
  - Moving `source-dir` (e.g. `src` → `lib`) without changing the public API yields identical qualified module names and API signatures → classified as `PATCH`.
  - Removing or changing an exposed type or value in a nested module → classified as `MAJOR`.

## Consequences

- **Nested public modules work end to end**: packages can organize public APIs into namespaces (`Domain.Greeting`, `Admin.Greeting`, `A.Util`, `B.Util`) without name collisions, bundle them with `punk bundle`, and consume them with full type-alias and interface support.
- **Zero Roc fork changes**: relies solely on Roc's existing `package [...]` + `import /<Path> as <Binding>` discovery and `rocBundle`, keeping upstream Roc merges untouched.
- **Backwards compatible**: existing flat packages (`json`, `punk-jwt`) produce byte-identical `main.roc` and bundles; older bundles without `# punk-modules v1:` keep resolving unchanged.
- **Single source of truth**: eliminates three divergent `main.roc` parsers in favor of `src/punk/package_modules.zig`, and enforces strict consistency (`P502`) between `punk.toml`, `main.roc`, and the `# punk-modules v1:` table.
- **Clean exit from Roc (roadmap L)**: public module names and relative source paths are independent of Roc; only `roc_binding` and `main.roc` emission belong to the Roc target and disappear when punk compiles directly.
- **Non-goals**:
  - Re-exporting an internal file under a different public name than its path (e.g. mapping `Internal/Foo.punk` to public `Public.Bar`) is not part of `punk.toml` today; the table format keeps `source_path` explicit so it could support that later without a format break if ever wanted.
  - Carrying package `name` or `version` inside `main.roc` (handled separately by the git index in [ADR 0003](0003-package-versions.md)).
