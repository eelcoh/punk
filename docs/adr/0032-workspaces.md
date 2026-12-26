# ADR 0032: Workspaces and Deployment Units

- **Status**: Proposed
- **Context**: [#508](https://github.com/eelcoh/punk/issues/508), before the [voetbalpool port](https://github.com/eelcoh/punk/issues/367)
- **Amends**: [ADR 0029](0029-project-model-and-name-resolution.md), sections 1, 6 and 7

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

`punk new workspace pool` creates this starting tree. The last three
directories are for the team to fill in. Existing single projects and
scripts retain the rules of ADR 0029.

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
  libs/contract/
    punk.toml
    src/Prediction.punk
  infra/                 Terraform and routing
  tools/                 repository scripts
  tests/                 cross-app integration tests
```

The root manifest lists directories explicitly. It has no app, platform
or grants. A member has exactly one of `[app]` and `[package]`.

```toml
# pool/punk.toml
[workspace]
punk = "v0.1.12" # example release pin
members = ["apps/server", "apps/browser", "libs/contract"]
```

```toml
# libs/contract/punk.toml
[package]
exposes = ["Prediction"]
```

```toml
# apps/server/punk.toml
[app]
platform = "server"

[packages]
Contract = { path = "../../libs/contract" }
```

A local package can omit its version and uses the existing source-dir and
exposes rules. Only members of the same workspace can use a path edge.
Reject it in standalone projects.

The browser declares the same package and selects its own platform.
Both import `Contract.Prediction as Prediction`. That module defines the
wire type and both JSON codecs. The server decodes a submitted prediction
with the same codec the browser tests against its encoder. Keep database
rows and UI state private to their apps. Test a round trip, a fixed JSON
fixture for older clients and rejection of malformed input in the library.
A round trip alone would miss a field renamed on both sides.

Resolve member paths from the root and package paths from the declaring
manifest. Canonicalize through symlinks before checking containment and
identity. Reject missing, duplicate, nested or escaping members, nested
workspaces, undeclared targets, dependencies on apps and cycles. Report
the offending path or cycle at its manifest. Only exposed modules cross
a member boundary. Libraries can depend on other libraries and pure
packages. They have no entry point, platform imports or grants, even
transitively. A local dependency selects the checked-out source directly.
Version selection stays with [#110](https://github.com/eelcoh/punk/issues/110).

The browser lists the public server origins in `[capabilities.http] allow`.
A reverse proxy can keep one origin after a split. Add both origins if
the browser contacts two hosts directly.

### Rust host crates

In a mixed repository, give Cargo its own root at `rust/Cargo.toml`.
Run `cargo ambit` there. Its app rules apply to `rust/apps/*`, while
`apps/*` at the repository root contains punk members. A generated
`.punk/host` is outside those Rust app checks. CI must build and audit
that host separately. A pure punk workspace needs no `rust/` directory.

Keep the default host at the member's `.punk/host` and preserve legacy
server and TUI lookup. For an embedded app, allow an explicit crate
directory relative to the member manifest. For example, an app under
`apps/ui` can reuse the existing Rust host with this manifest:

```toml
[app]
platform = "tui"
host = "../../rust/ui-host"
```

Resolve the path through symlinks and require a crate manifest inside
the workspace. Reject a missing or invalid explicit host without falling
back or generating a second crate. Pass the member root and selected
unit's capability record to the host build independently of Cargo's
working directory. The host path grants no additional capabilities.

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

### One server first

Without `[routes]`, existing servers (including Notes and Users) keep
their own Main router. To opt in, move registrations into group modules
and export `Main.wrap` for the shared middleware. In this mode a generated
entry point replaces the handwritten router. Reject a second entry point
or a missing wrapper. A server without middleware exports an identity
wrapper. Require route groups before accepting deployment assignments.

The server declares its route groups once in its manifest. Each names a
module exporting a route table. The compiler generates the registration
code for the selected tables and passes the combined table to the common
generated entry point. The starter registers both groups.

```toml
# apps/server/punk.toml, continued
[routes]
predictions = "Predictions"
scores = "Scores"
```

With no deployment section, one unit named `server` serves every group.
To split it, add only this configuration and route the same public paths
to the corresponding artifacts in infrastructure.

```toml
[deploy.writes]
groups = ["predictions"]

[deploy.reads]
groups = ["scores"]
```

Require a complete partition. Reject empty units, unknown groups, repeated
or missing assignments and conflicting public routes across all tables.
Two routes conflict if their methods match and any path can match both,
even in different units. For example, GET /scores/:id and GET /scores/latest
overlap. Compare the patterns using the router’s segment rules.
Validate unit names as single safe directory names. A group cannot import
another group's handlers. Extract shared logic into ordinary modules.
A direct call cannot silently become an HTTP request. Groups that depend
on shared in-memory state or one transaction must stay together until
that dependency is removed.

Apply `Main.wrap` to each generated table inside the same error boundary.
Include the wrapper and its dependencies in every unit's closure. Each handler still declares its request needs under
[ADR 0025](0025-request-needs-and-middleware.md). A scores handler does
not acquire a user merely because predictions requires one. These are
code boundaries. Groups in one process share its memory, failure domain
and host grants. Use separate deployments and credentials when process
isolation matters.

### Commands and review

Find the nearest member manifest and its enclosing workspace. Build the
member graph once per command. Use the same resolved member and module
identities for editor checks, translation and capability analysis.

| Command | At the workspace root | In a member |
| --- | --- | --- |
| `punk check` | Check libraries before their consumers and validate every deployment, failing on stale records | Check this member and its dependencies in context |
| `punk build` | Build each server unit and the browser assets | Build this app's units, or validate a library's exports without emitting an executable |
| `punk test` | Run every member suite once, including contract fixtures | Run this member's suite with its dependencies available |
| `punk fmt`, `punk fix` | Visit each member's sources once | Edit only the selected member |

Explicit file arguments keep their owning member's context. Traverse
independent members in manifest order, qualify diagnostics by member and
fail the command if any selected target fails. Never walk into generated
outputs, infrastructure or undeclared directories. The root CI job runs
cross-app tests separately against the built artifacts.

For each server unit, start at its generated entry point and follow the
reachable modules, including common middleware. Derive rights, queries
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

Each explicit unit produces `build/<app>-<unit>` for the selected container
or Hermit target. Inherit the app's `[limits]` and `[telemetry]`. Select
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

After acceptance, separate PRs add the project model, scaffolding and
commands, then deployment grouping and per-unit records. A golden test
creates the workspace, checks, builds and tests it, splits the server
without touching source and verifies the two records and identical route
behavior. Negative cases cover path escapes, cyclic imports, platform
leakage and stale grants. Ship the guide, `llms.txt` and workspace skill
with the commands. No changes to ambit core, upstream Roc or the
voetbalpool checkout are required for this decision.
