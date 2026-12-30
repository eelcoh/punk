# ADR 0032: Workspaces and Deployment Units

- **Status**: Accepted (2026-12-28)
- **Context**: [#508](https://github.com/eelcoh/punk/issues/508), before the [voetbalpool port](https://github.com/eelcoh/punk/issues/367)
- **Amends**: [ADR 0029](0029-project-model-and-name-resolution.md), sections 1, 6 and 7

## Summary

A workspace lets the server and browser share a package. By default,
the server runs as one process and keeps its router in `Main`. To split
it, rewrite its `case` branches as declarative route tables and list their modules
under `[deploy.<name>]`. Each section names one server with its own
capability record. The same layout can
build for a container or a Hermit microVM.

## Context

The voetbalpool has three Go services, an Elm client and one CI pipeline.
When we port it, we want to change a prediction's JSON representation in
one place. We also want to start with one server and decide later whether
serving scores deserves a separate deployment. Today a project has one
app, one platform and one reviewable record of its rights. Which of those
belongs to the repository, and which belongs to a running program?

## Options considered

1. **Independent projects and a root Makefile.** This works for running
   commands. An editor checking a shared file still cannot tell which
   projects consume it, and each server needs its own route wiring.
2. **One app with multiple entry points.** A browser and a server would
   share a platform context or require exceptions throughout name
   resolution. A single capability record would hide which binary gets
   database access.
3. **A workspace of projects, with deployment units inside a server app
   (chosen).** The workspace owns membership. Each app owns its platform
   and allowed effects. Each deployed unit accounts for its own use.

## Decision

### Membership and imports

`punk new workspace pool` creates this starting tree. The team fills in
`infra/`, `tools/` and `tests/`. Standalone projects and scripts use
the project rules in ADR 0029.

```text
pool/
  punk.toml
  apps/server/
    punk.toml
    src/Main.punk
    src/Predictions.punk
    src/Scores.punk
  apps/browser/
    punk.toml
    src/Main.punk
  libs/                  workspace-local punk packages
    contract/
      punk.toml
      src/Prediction.punk
  infra/                 Terraform and routing
  tools/                 repository scripts
  tests/                 cross-app integration tests
```

The root manifest lists app directories in `members`. It has no app,
platform or grants. A direct child of `libs/` with a `[package]` manifest
is an implicit member. Its directory name is its workspace package
name. Each member has exactly one of `[app]` and `[package]`.

```toml
# pool/punk.toml
[workspace]
punk = "v0.1.12" # example release pin
members = ["apps/server", "apps/browser"]
```

```toml
# libs/contract/punk.toml
[package]
exposes = ["Prediction"]

[packages]
Json = "json"
```

```toml
# apps/server/punk.toml
[app]
platform = "server"

[packages]
Contract = "contract"
```

```toml
# apps/browser/punk.toml
[app]
platform = "browser"

[packages]
Contract = "contract"
```

In a workspace, resolve a bare package name such as `"contract"` among
the packages in `<workspace root>/libs/` and the names bundled with the
pinned punk release. `Contract` is the import name and `"contract"`
selects `libs/contract`. A name present in both sets, such as a local
`libs/json` alongside bundled `json`, is an error at the workspace
manifest. For an unknown bare name, report the dependency line, list
the bundled names and the workspace libraries, and offer a close-name
hint when possible. The same lookup applies to a workspace library's
own `[packages]`. Standalone projects use ADR 0029's bare-name rules.

A workspace library may omit its version and uses the existing
`source-dir` and `exposes` rules. An explicit relative path written as
a text containing `/` resolves from the declaring manifest. In a
workspace it must target a package member of that same workspace.
A standalone project cannot use a path edge to a workspace member.
URL dependencies follow ADR 0029.

Both apps import `Contract.Prediction as Prediction`. That module defines
the wire type and both JSON codecs. The server decodes a submitted
prediction with the same codec the browser tests against its encoder.
Keep database rows and UI state private to their apps. Test a round
trip, a fixed JSON fixture for older clients and rejection of malformed
input in the library. A round trip alone would miss a field renamed on
both sides.

Resolve paths in `members` from the workspace root. Canonicalize through
symlinks before checking containment and identity. Reject missing,
duplicate, nested or escaping members, nested workspaces, undeclared
targets, dependencies on apps and cycles. Report the offending path or
cycle at its manifest. Only exposed modules cross a member boundary.
Libraries can depend on other libraries and pure packages. They have no
entry point, platform imports or grants, even transitively. A local
dependency selects the checked-out source directly. Version selection
stays with [#110](https://github.com/eelcoh/punk/issues/110).

The browser lists the public server origins in `[capabilities.http] allow`.
A reverse proxy can keep one origin after a split. Add both origins if
the browser contacts two hosts directly.

### Rust host crates

In a mixed repository, use one Cargo workspace at `rust/Cargo.toml`.
Rust crates declare shared dependencies with Cargo's `workspace = true`
syntax. Punk's `[packages]` table resolves punk packages. Run
`cargo ambit` from `rust/`. Its app rules apply to `rust/apps/*`, while
`apps/*` at the repository root contains punk app members. CI builds and
audits the generated `.punk/host` separately. A pure punk workspace
needs no `rust/` directory.

For an embedded app, `host` can select an existing crate. Inside a
workspace a bare name such as `"ui-host"` resolves under the workspace's
`rust/` directory. For example, an app under `apps/ui` can use
`rust/ui-host` with this manifest:

```toml
[app]
platform = "tui"
host = "ui-host"
```

A host value containing `/` is a path relative to the member manifest.
Resolve either form through symlinks and require a crate manifest
inside the workspace. An invalid explicit host is an error. When
`host` is absent, use the generated `.punk/host` or the legacy server
and TUI lookup. Discover tool binaries through the existing `libexec`
lookup. Pass the member root and selected unit's capability record to
the host build independently of Cargo's working directory. The host
path grants no additional capabilities.

The root `[workspace].punk` pins one exact release for all members.
Scaffolding writes the creating release. Member commands and CI read
the same pin, reject member overrides and report a mismatched compiler
before building. A host invoked directly by Cargo follows the member
manifest to the workspace root and checks the same pin. Standalone
projects keep their current version rules.

As a follow-up, ship a shared `punk-build` crate for host build scripts
to locate the workspace, check the compiler version, compile the selected
unit and emit Cargo link and rebuild instructions. Keep this integration
in the host crate outside `rust/apps/`. Ambit forbids build scripts on
app crates. An audited Rust app can depend on the host library under
its normal dependency rules.

### From one server to two

With no `[deploy.<name>]` sections, the voetbalpool has one server.
Its `case` router in `Main` matches `POST /predictions` and `GET /scores`,
using handlers in `Predictions` and `Scores`. The process gets the
grants used by both handlers, including the prediction insert and
the scores read. Existing apps also keep this layout.

To split it, rewrite the router as tables in the handler modules. Each
exports a table named `routes` of type `Http.Routes`. Keep the middleware
in `Main.wrap` and use an identity wrapper if there is no middleware.
Then add these sections to the app manifest:

```toml
[deploy.entry]
routes = ["Predictions"]

[deploy.standings]
routes = ["Scores"]
```

`entry` and `standings` are names chosen by the team. Each must be a
single safe directory name. Each `routes` list names app modules directly.
Here, `"Predictions"` refers to `src/Predictions.punk` and its exported
`routes` value. The compiler generates a router for each server. The
`entry` unit serves `POST /predictions` with the prediction insert grant.
The `standings` unit serves `GET /scores` with the scores read grant.
The handlers and public paths stay the same.

With any deployment section, discover route tables in the app's own
source tree, including modules that nothing imports yet. Exclude package
sources, tests and generated files. An exported value named `routes`
in that tree must have type `Http.Routes`. Every module exporting such a
table must be listed exactly once across all units. Report the module
by name if its assignment is missing or repeated, or if a listed module
is unknown or fails to export the required table. Reject empty units.
In this mode, `Main` supplies the shared wrapper for routing. If it
still supplies a hand-written server entry point or exports a route
table, report an error that tells the author to convert the router
to tables in route modules and export `Main.wrap`.

### Route tables for split servers

`Http.Routes` is a proposed server API. A single server without deployment
sections keeps its existing `case` on `(Http.method req, Http.segments req)`.
The compiler cannot infer a complete path inventory from arbitrary code.
For split servers it reads a static list of method, pattern and handler
entries, for example (proposed syntax):

```punk
routes : Http.Routes
routes =
    [ Http.get "/scores/latest" latest!
    , Http.get "/scores/:id" byId!
    ]
```

A literal matches one exact segment. A whole segment named `:param`
captures one nonempty segment from `Http.segments` as a `Str`. The
generated dispatcher passes captures in path order, then the request.
Here `latest!` takes a `Request` and `byId!` takes a `Str` and a `Request`.
Both return `Result Response e` with the server's error type. Check the
handler signature against the pattern at build time. The route adapter
parses captures (returning 400 for invalid input) and applies
`Http.with!` or `Http.with2!` to the request for any required user or
body before calling the domain handler. Generate dispatch and
`routes.json` from the same checked entries.

Within a unit, match the method and complete path first. Among matches,
prefer a literal at the first segment where one pattern has a literal
and the other a parameter. Thus `GET /scores/latest` wins over
`GET /scores/:id` regardless of module order. Reject ties, including
patterns differing only in capture names. Across units reject any
same-method overlap, including that pair, because the proxy must be
able to assign each request to one unit. Reserve the host probes
`/livez` and `/readyz` in every unit (#525, P507). Reject only literal
patterns equal to a probe path. Parameter patterns such as `/:code`
are allowed. The host answers probe requests before dispatch, so these
handlers never receive the reserved paths.

Route modules share code through ordinary modules and cannot import each
other's handlers. A direct call cannot silently become an HTTP request.
Routes that rely on shared in-memory state or one transaction must stay
together until that dependency is removed.

Apply `Main.wrap` to each generated dispatcher inside the same error boundary.
Include the wrapper and its dependencies in every unit's closure. Each
handler declares its request needs under
[ADR 0025](0025-request-needs-and-middleware.md). A scores handler does
not acquire a user merely because predictions requires one. Routes in
one process share memory, the failure domain and host grants. Use
separate deployments and credentials when process isolation matters.

### Runtime and infrastructure

The deployment sections select what runs together. At build time,
`punk build --runtime=container` or `punk build --runtime=hermit` selects
how the server runs. Use `--runtime` because `--target` already selects
the compiler target. The container is the default and uses the existing
Linux server build and container packaging. The Hermit artifact runs on
Firecracker under [ADR 0020](0020-microvm-deployment.md).

Initially, the Hermit build delegates to `unikernel.sh` in the resolved
host crate (`.punk/host/unikernel.sh` for generated hosts). The CLI passes
the selected entry point, capability record and output location. Each
explicit unit uses its own output directory at `build/<app>-<unit>` for
either runtime. The app code, unit layout, grants and capability records
are identical for both builds. A single checkout can build and publish
both artifacts by publishing each result before reusing its output
directory.

The team maintains its Terraform or equivalent in `infra/`. It records
the hosting platform and runtime for each server per environment, which
build artifact and capability record to deploy, and where public URL
paths are routed. It also provisions the databases and configures the
separate `punk migrate` job for a split. The build emits a `routes.json`
file in each explicit unit's output directory with HTTP methods and path
patterns from its validated route tables. Infra can check its public
routing against these lists.

The first voetbalpool deployment uses a Cloud Run container with
Postgres. Prove the Hermit artifact separately on a Firecracker host
with KVM.

### Commands and review

Find the nearest member manifest and its enclosing workspace. Build the
member graph once per command. Use the same resolved member and module
identities for editor checks, translation and capability analysis.

| Command | At the workspace root | In a member |
| --- | --- | --- |
| `punk check` | Check libraries before their consumers and validate every deployment, failing on stale records | Check this member and its dependencies in context |
| `punk build` | Build each server unit and the browser assets | Build this app's units, or validate a library's exports without emitting an executable |
| `punk test` | Run every member suite once, including contract fixtures | Run this member's suite with its dependencies available; their own `expect`s are not run again |
| `punk fmt`, `punk fix` | Visit each member's sources once | Edit only the selected member |

Explicit file arguments keep their owning member's context. Traverse
independent members in manifest order, qualify diagnostics by member and
fail the command if any selected target fails. Never walk into generated
outputs, infrastructure or undeclared directories. The root CI job runs
cross-app tests separately against the built artifacts.

For each server unit, start at its entry point (`Main` for the default
server, generated for an explicit unit) and follow its reachable modules,
including common middleware. Derive rights, queries
and package origins from that closure. Record a local origin by
workspace-relative member path and SHA-256 of its manifest and sources.
Hash files in relative path order, prefixing each path and file body
with its byte length as an unsigned 64-bit big-endian integer. Use
UTF-8 paths with slash separators and exclude generated outputs. Check uses against the app's ceiling
(P501), and grant only the rights computed for that unit. An unresolved
edge fails the build. A read-only scores unit must never inherit a write
query reachable only from predictions.

`punk check --schema` writes the default server's committed
`.punk/capabilities.json` as today. For explicit units it writes
`.punk/units/<name>/capabilities.json` relative to the app instead.
Each host build consumes only its own record and has a separate output
directory. Libraries have no deployment record. Browser assets keep
their platform's checks and receive no server grants.

Each explicit unit inherits the app's `[limits]` and `[telemetry]`. Select
only settings, secrets and allowed secret origins used by the unit,
including middleware and enabled host features.

For explicit Postgres deployments, run a separate `punk migrate` job once
per database before rollout. Only that job gets owner credentials. It
applies the app's schema.sql and grants each runtime role its unit's
privileges and read access to the schema version. Stop rollout on failure.
At startup each database consumer checks for the exact bundled version,
refusing missing, older or newer versions without applying SQL as owner.
Keep startup migration for the default single unit.

CI runs formatting checks, check, test and build from the root. Regenerate
schemas in a clean checkout and compare the exact set of expected records
and their contents with Git, including missing, untracked and obsolete
records. Reject stale records before packaging. Review a split as the
removal of the old record and the addition of both new ones. Publish each
artifact with its matching record. Exercise both public routes through
the same integration tests in either layout.

## Consequences

The workspace can share a contract without publishing a package. A
contract change requires testing all consumers. Independently deployed
clients still need compatible wire changes. Splitting adds routing,
credential provisioning and rollout coordination.

The first implementation PRs add workspace and member discovery, local
packages under `libs/`, `punk new workspace` and the root and member
commands. Ship the guide, `llms.txt` and workspace skill with those
commands. A golden test creates, checks, builds and tests a workspace
with one server, a browser and a shared contract. This is the scope the
voetbalpool port needs first. Negative cases cover path escapes, bundled
name collisions, unknown package names, cyclic imports and platform
leakage.

Later PRs add deployment sections, generated routers, per-unit records
and route lists, runtime selection and `punk migrate`. Extend the golden
test by rewriting the case branches as tables and adding the two
deployment sections. Verify the same behavior on both public paths and
the expected grants in each unit's record. Add failure cases for missing
or repeated assignments, cross-unit overlaps, reserved probes and stale
records. Test literal precedence within a unit and reject ambiguous ties. No changes
to ambit core, upstream Roc or the voetbalpool checkout are required for
this decision.
