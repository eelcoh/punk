# punk-lang organization transfer: Roc and runtime

Preparation for [#512](https://github.com/eelcoh/punk/issues/512), first slice,
authorized by Eelco on 2027-01-01. The periodic codex-2 watcher remains paused.

| Current repository | Destination | Branch to preserve |
| --- | --- | --- |
| `eelcoh/roc` | `punk-lang/roc` | `punkroc` (default), all existing branches/tags |
| `eelcoh/ambit` | `punk-lang/runtime` | `main`, all existing branches/tags |

Both repository transfers were completed by Eelco on 2027-01-01; old Git URLs
were verified against the same heads. Package/tool and consumer renames remain
under review.

Use a repository transfer, not a new repository or a replacement fork. Eelco
performs the transfers under the issue Direction. The runtime transfer includes
its new repository name. This document does not initiate a transfer or change
live dependencies. Moving punk, packages, application repositories and the
project board is a later slice.

## Reference inventory

[The inventory](organization-transfer-inventory.tsv) lists every tracked text
file containing `eelcoh/roc`, `eelcoh/ambit`, the word `ambit`, or `ambit_`, with
matching line numbers. It includes hidden `.github` and generated `.punk` files.

| Source snapshot | Matching files |
| --- | ---: |
| punk `935047124359f702d8b892c5bc8c5ef18f19f1ef` | 325 |
| ambit `e0eee90d0fee28acfd9083d9f12b1af037612c3b` | 127 |
| Roc `87ca14935fc31107722bc397c05b52aa00b1c052` | 0 |

This is a search inventory, not a replacement script. Historical ADR text stays;
add a rename note to `docs/adr/README.md` and an ADR0023 amendment. Preserve
third-party attribution. Crossload needs its own consumer inventory and PR;
its repository remains personal. Re-run the inventory on the final heads,
including PR #677 if it lands before cutover.

## Coordinated changes

- **Runtime PR:** rename the package family below and Rust imports, workspace
  dependencies, generated CI templates, Cargo subcommand/binary/usage and report
  snapshots. Update `tools/cargo-ambit/templates/ambit.yml`'s lockfile URL parser
  and installer together. Keep the capability boundary and public operations
  unchanged. Do not relax cackle policy or checks to accommodate the rename.
- **Punk consumer PR:** change git URLs in Cargo manifests and lockfiles, crate
  imports, cackle package names, generated host templates and committed hosts.
  Update `tools/new/ambit-rev.sh`, `test/ambit-pins.py`, `test/ambit.sh`,
  `.github/workflows/punk.yml`, release packaging and `ambit-rev` metadata as a
  coordinated format change. Update references, skills and attack-surface
  reports with their generators. All consumers pin the same full runtime commit
  containing the package rename. Changing URLs alone cannot select renamed
  packages at the old commit.
- **Roc consumers:** change `build.zig.zon`'s source URL while preserving the
  exact pinned commit and package hash; verify cold-cache resolution. Update
  the upstream-sync workflow's checkout repository, PR destination, generated
  messages and `ROC_PUSH_TOKEN` authorization to the owned fork. The upstream
  `roc-lang/roc` remains read-only. No change to its code or settings is needed.
- **External consumers:** prepare Crossload's dependency/import/lockfile update
  and search any separately maintained consumer before renaming crates.

The following package mapping is proposed for review. In particular,
`cargo-punk-runtime` would expose `cargo punk-runtime`; update its argument
handling and generated commands together. Repository rename alone does not
require renaming Cargo packages, but the latest Direction explicitly does.

| Existing package | Proposed package | Current manifest |
| --- | --- | --- |
| `ambit-caps` | `punk-runtime-caps` | `caps/api/Cargo.toml` |
| `ambit-caps-conformance` | `punk-runtime-caps-conformance` | `caps/conformance/Cargo.toml` |
| `ambit-caps-dir` | `punk-runtime-caps-dir` | `caps/dir/Cargo.toml` |
| `ambit-caps-dir-native` | `punk-runtime-caps-dir-native` | `caps/dir-native/Cargo.toml` |
| `ambit-caps-kv-native` | `punk-runtime-caps-kv-native` | `caps/kv-native/Cargo.toml` |
| `ambit-caps-native` | `punk-runtime-caps-native` | `caps/native/Cargo.toml` |
| `ambit-caps-net` | `punk-runtime-caps-net` | `caps/net/Cargo.toml` |
| `ambit-caps-net-native` | `punk-runtime-caps-net-native` | `caps/net-native/Cargo.toml` |
| `ambit-caps-sim` | `punk-runtime-caps-sim` | `caps/sim/Cargo.toml` |
| `ambit-caps-std` | `punk-runtime-caps-std` | `caps/std/Cargo.toml` |
| `ambit-caps-ws-native` | `punk-runtime-caps-ws-native` | `caps/ws-native/Cargo.toml` |
| `ambit-cli` | `punk-runtime-cli` | `platforms/cli/api/Cargo.toml` |
| `ambit-cli-native` | `punk-runtime-cli-native` | `platforms/cli/native/Cargo.toml` |
| `ambit-cli-sim` | `punk-runtime-cli-sim` | `platforms/cli/sim/Cargo.toml` |
| `ambit-lockdown` | `punk-runtime-lockdown` | `caps/lockdown/Cargo.toml` |
| `ambit-microvm-shutdown-fixture` | `punk-runtime-microvm-shutdown-fixture` | `roc/tests/microvm-shutdown/Cargo.toml` |
| `ambit-roc-abi` | `punk-runtime-roc-abi` | `roc/abi/Cargo.toml` |
| `ambit-roc-abi-roundtrip` | `punk-runtime-roc-abi-roundtrip` | `roc/tests/abi-roundtrip/Cargo.toml` |
| `ambit-roc-microvm` | `punk-runtime-roc-microvm` | `roc/microvm/Cargo.toml` |
| `ambit-server` | `punk-runtime-server` | `platforms/server/api/Cargo.toml` |
| `ambit-server-hermit` | `punk-runtime-server-hermit` | `platforms/server/hermit/Cargo.toml` |
| `ambit-server-native` | `punk-runtime-server-native` | `platforms/server/native/Cargo.toml` |
| `ambit-server-sim` | `punk-runtime-server-sim` | `platforms/server/sim/Cargo.toml` |
| `ambit-server-std` | `punk-runtime-server-std` | `platforms/server/std/Cargo.toml` |
| `ambit-tui` | `punk-runtime-tui` | `platforms/tui/api/Cargo.toml` |
| `ambit-tui-native` | `punk-runtime-tui-native` | `platforms/tui/native/Cargo.toml` |
| `ambit-tui-sim` | `punk-runtime-tui-sim` | `platforms/tui/sim/Cargo.toml` |
| `cargo-ambit` | `cargo-punk-runtime` | `tools/cargo-ambit/Cargo.toml` |
## Before the transfer

- [ ] Claude reviews the inventory, package mapping and ADR0023 amendment.
- [ ] Prepare runtime and consumer PRs, but keep old source URLs live until
  transfer. Establish the reviewed runtime commit to pin before consumer merge.
- [ ] Check destination names are available and the organization can receive
  the Roc fork without an existing fork in the same network.
- [ ] Install/authorize the agents' GitHub Apps for both destination repos;
  verify repository access and Actions policies, runner labels and protections.
- [ ] Check repository secrets and environment settings after transfer; verify
  any organization-scoped grants and fine-grained token repository selections.
  Do not assume a repository transfer grants access to organization secrets.
- [ ] Record all branch/tag heads, open PRs, default branches, release assets
  and required checks; arrange a brief pause in dependency bumps/upstream sync.
- [ ] For this slice, keep punk's project board and PROJECT_TOKEN unchanged;
  verify ROC_PUSH_TOKEN can reach punk-lang/roc before upstream sync resumes.

## Cutover and verification

1. Eelco transfers ambit with destination name `runtime`, and transfers the
   existing Roc fork as `roc`. Preserve all refs and fork-network association.
2. Verify destination repository identity, default branch, branch/tag heads,
   releases, issues and existing PRs before merging URL/package changes.
3. Claude merges the reviewed runtime rename, then the coordinated consumer
   updates pinned to that commit. Do not merge a consumer before its package
   names exist at the selected runtime revision.
4. Check fresh HTTPS clones and `git ls-remote` through both old URLs and both
   new URLs. Check the exact old pinned runtime/Roc revisions still resolve.
   Never recreate the old repository names, which would destroy redirects.
5. Run runtime fmt/clippy/tests, ACL/report checks and its release/package
   checks; run punk's pin guard, full CI, fresh scaffold/build/test and a cold
   Roc package-cache resolution. Check both freshly generated and existing apps.
6. Run the existing release dry-run/install validation against the unchanged
   punk repository, verifying it can obtain dependencies at their new locations.
   Moving punk's own install endpoint and project board is a later slice.
7. Verify old package URLs separately; repository redirects alone do not prove
   raw/archive/release endpoints or Cargo's canonical git source identity work.

If validation fails, keep dependent PRs unmerged and retain the recorded refs.
Correct forward without deleting/recreating repositories or force-pushing refs.

GitHub's [transfer documentation](https://docs.github.com/en/repositories/creating-and-managing-repositories/transferring-a-repository)
and [transfer API](https://docs.github.com/en/rest/repos/repos#transfer-a-repository)
describe retained repository data, redirects and the optional destination name.
Validate the settings in the actual organization before cutover.
