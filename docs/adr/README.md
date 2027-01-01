# Architecture Decision Records

Historical naming: `eelcoh/ambit` moved to `punk-lang/runtime` on 2027-01-01.
The coordinated package/tool rename is recorded in ADR0023's runtime-name
amendment. Earlier ADR text retains the names used when those decisions were
made. The owned Roc fork moved to `punk-lang/roc`; upstream remains unchanged.


Architecture Decision Records (ADRs) for punk-lang live in this directory.
Every design or architecture decision gets an ADR in English, numbered
sequentially, following the format of [ADR 0009](0009-request-isolation.md).

## Index

| ADR | Title | Status | References |
| --- | --- | --- | --- |
| [0001](0001-integer-overflow.md) | Integer Overflow and Crash-Free Arithmetic Policy | Decided by [ADR 0009](0009-request-isolation.md) | [#45](https://github.com/eelcoh/punk/issues/45), [#49](https://github.com/eelcoh/punk/issues/49), [#53](https://github.com/eelcoh/punk/issues/53) |
| [0002](0002-compiler-review-brief.md) | Compiler-Generated Review Briefs (`punk review`) | Proposed | [#102](https://github.com/eelcoh/punk/issues/102), [#56](https://github.com/eelcoh/punk/issues/56), [#52](https://github.com/eelcoh/punk/issues/52) |
| [0003](0003-package-versions.md) | Package Versions, Enforced Semver and a Git Index | Proposed | [#109](https://github.com/eelcoh/punk/issues/109)–[#113](https://github.com/eelcoh/punk/issues/113), [#117](https://github.com/eelcoh/punk/pull/117) |
| [0004](0004-deploy-capability-grants.md) | Capability-Derived Postgres Grants and Pinned Container Builds | Proposed | [#103](https://github.com/eelcoh/punk/issues/103), [#92](https://github.com/eelcoh/punk/issues/92), [#105](https://github.com/eelcoh/punk/pull/105) |
| [0005](0005-outbound-http-capability.md) | Capability-Gated Outbound HTTP Client (`[capabilities.http]`) | Proposed | [#104](https://github.com/eelcoh/punk/issues/104) |
| [0006](0006-startup-arguments.md) | Pass startup arguments as a list of strings | Accepted | [#134](https://github.com/eelcoh/punk/issues/134) |
| [0007](0007-browser-webassembly.md) | WebAssembly as the punk-lang Browser Target | Spike; amendment on a text module platform Accepted (2026-12-23) | [#368](https://github.com/eelcoh/punk/issues/368) |
| [0008](0008-editable-examples.md) | Editable Examples for punk-lang | Accepted (2026-12-09) | [#129](https://github.com/eelcoh/punk/issues/129), [#121](https://github.com/eelcoh/punk/issues/121), [#120](https://github.com/eelcoh/punk/issues/120) |
| [0009](0009-request-isolation.md) | One Bad Request Ends Only That Request | Accepted | [#45](https://github.com/eelcoh/punk/issues/45), [#53](https://github.com/eelcoh/punk/issues/53) |
| [0010](0010-incoming-request-timeout.md) | Incoming Request Timeouts | Accepted (2026-12-06) | [#156](https://github.com/eelcoh/punk/issues/156) |
| [0011](0011-linux-request-stack-overflow.md) | Isolate Request Stack Overflow on Linux | Accepted (2026-12-06); Hermit amendment Accepted (2026-12-16) | [#157](https://github.com/eelcoh/punk/issues/157), [#214](https://github.com/eelcoh/punk/issues/214) |
| [0012](0012-missing-punk-toml.md) | Require `punk.toml` for Server Apps | Accepted (2026-12-06) | [#158](https://github.com/eelcoh/punk/issues/158) |
| [0014](0014-nested-public-modules.md) | Nested Public Modules in punk-lang Packages | Accepted (2026-12-07) | [#150](https://github.com/eelcoh/punk/issues/150) |
| [0015](0015-project-layout-and-commands.md) | Project Layout, Hidden Rust Hosts, and Project Commands | Accepted (2026-12-03 – 2026-12-04) | [#123](https://github.com/eelcoh/punk/issues/123), [#124](https://github.com/eelcoh/punk/pull/124), [#125](https://github.com/eelcoh/punk/pull/125), [#127](https://github.com/eelcoh/punk/pull/127) |
| [0016](0016-package-source-directory.md) | Package Source Directory (`src/` and `[package] source-dir`) | Accepted (2026-12-04) | [#126](https://github.com/eelcoh/punk/pull/126), [#117](https://github.com/eelcoh/punk/pull/117) |
| [0017](0017-migration-history-and-schema-version-guard.md) | Migration Source History and Newer-Schema Startup Guard | Accepted (2026-12-05) | [#141](https://github.com/eelcoh/punk/issues/141), [#145](https://github.com/eelcoh/punk/pull/145) |
| [0019](0019-hermit-database-ca.md) | Custom Postgres CA Certificates on Hermit | Accepted | [#186](https://github.com/eelcoh/punk/issues/186), [#187](https://github.com/eelcoh/punk/pull/187) |
| [0020](0020-microvm-deployment.md) | MicroVM Deployment for punk-lang Servers | Accepted (amended 2026-12-17 and 2026-12-22) | [#8](https://github.com/eelcoh/punk/issues/8) |
| [0021](0021-keep-roc-as-backend.md) | Keep Roc as punk-lang's Long-Term Compiler Backend | Accepted (2026-12-11); amendment on inferred types for arity Accepted (2026-12-23) | Roadmap L, [#50](https://github.com/eelcoh/punk/issues/50), [#415](https://github.com/eelcoh/punk/issues/415) |
| [0022](0022-toolchain-simplification.md) | A Simpler Toolchain While Keeping Roc | Accepted (2026-12-11) | Roadmap G, [ADR 0015](0015-project-layout-and-commands.md) |
| [0023](0023-ambit-roc-platforms.md) | ambit as the Foundation for Roc Platforms | Accepted (2026-12-11) | [#8](https://github.com/eelcoh/punk/issues/8) |
| [0024](0024-query-ir-rendered-by-platform.md) | Query Pipelines as Typed Data, Rendered by the Platform | Accepted (2026-12-11); composite-key amendment Accepted (2026-12-30) | [#572](https://github.com/eelcoh/punk/issues/572), [#19](https://github.com/eelcoh/punk/issues/19) |
| [0025](0025-request-needs-and-middleware.md) | Request Needs, Wrapper Middleware and One Error Boundary for JSON APIs | Accepted (2026-12-12) | [#57](https://github.com/eelcoh/punk/issues/57), [#215](https://github.com/eelcoh/punk/issues/215) |
| [0026](0026-hermit-secret-channel.md) | Pass Secrets to Hermit Unikernels Without the Kernel Command Line | Accepted (2026-12-13) | [#194](https://github.com/eelcoh/punk/issues/194), [#189](https://github.com/eelcoh/punk/issues/189), [#195](https://github.com/eelcoh/punk/issues/195) |
| [0027](0027-shared-element-ui-layer.md) | One elm-ui-Style UI Layer (`Element` + TEA) for the TUI and the Web | Accepted (2026-12-19); accessibility amendment Accepted (2026-12-30) | [#606](https://github.com/eelcoh/punk/issues/606), [#293](https://github.com/eelcoh/punk/issues/293), [#287](https://github.com/eelcoh/punk/issues/287), [#226](https://github.com/eelcoh/punk/issues/226) |
| [0028](0028-tui-host-commands-and-jobs.md) | Typed Host Commands and Streaming Jobs for the TUI | Accepted (2026-12-20) | [#295](https://github.com/eelcoh/punk/issues/295), [#226](https://github.com/eelcoh/punk/issues/226) |
| [0029](0029-project-model-and-name-resolution.md) | One Project Model and Resolved Names, Failing Closed | Accepted (2026-12-22) | [#340](https://github.com/eelcoh/punk/issues/340), [#342](https://github.com/eelcoh/punk/issues/342), [#343](https://github.com/eelcoh/punk/issues/343) |
| [0030](0030-browser-effects.md) | Browser Effects: HTTP as RemoteData, Fragment Routes, Storage, Scroll | Accepted (2026-12-25); amendment on the size of the window Accepted (2026-12-29); amendment on text for the clipboard Accepted (2026-12-30) | [#610](https://github.com/eelcoh/punk/issues/610), [#604](https://github.com/eelcoh/punk/issues/604), [#363](https://github.com/eelcoh/punk/issues/363), [#297](https://github.com/eelcoh/punk/issues/297) |
| [0031](0031-host-level-opentelemetry.md) | Host-Level OpenTelemetry (OTLP) Instrumentation | Accepted (2026-12-26) | [#331](https://github.com/eelcoh/punk/issues/331) |
| [0032](0032-workspaces.md) | Workspaces and Deployment Units | Accepted (2026-12-28) | [#508](https://github.com/eelcoh/punk/issues/508) |
| [0033](0033-punk-repl.md) | `punk repl`, a Native Runner for Pure punk Expressions | Accepted (2026-12-26) | [#142](https://github.com/eelcoh/punk/issues/142) |
| [0034](0034-punk-language-and-backends.md) | punk-lang, an Independent Language with a Replaceable Backend | Accepted (2026-12-27) | [#510](https://github.com/eelcoh/punk/issues/510) |
| [0035](0035-no-type-classes.md) | Module Conventions and Built-in Constraints Instead of Type Classes | Accepted (2026-12-28) | [#207](https://github.com/eelcoh/punk/issues/207) |
| [0036](0036-strict-arithmetic.md) | Explicit Arithmetic Failure in punk-lang | Accepted (2026-12-30) | [#511](https://github.com/eelcoh/punk/issues/511) |
| [0037](0037-maybe-and-result.md) | Maybe for Absence, Result for Failure | Accepted (2026-12-30) | [ADR 0036](0036-strict-arithmetic.md) |
| [0038](0038-transactional-business-events.md) | Typed Business Events and a Transactional Outbox | Accepted | [#332](https://github.com/eelcoh/punk/issues/332) |
