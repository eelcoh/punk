# Embedded punk TUI example

This example shows how an existing Rust binary owns `main` and embeds a punk
terminal app (`ui/`) as a library dependency (`embed-ui` at
`ui/.punk/host/`):

- **CLI flags override the settings file:** `--settings PATH`,
  `--workspace PATH`, `--greeting TEXT`.
- **First-run setup:** when the settings file is missing, the punk UI opens
  directly on its settings screen.
- **Restart without new quit API:** saving settings writes the file atomically,
  sets a host flag, and asks the app to quit (`Cmd.quit`). The outer loop in
  `src/lib.rs` reloads settings and starts the app again.
- **Host command:** `punk build`, `punk run` and `punk test` pass the public
  `bin/punk` command to Cargo as `PUNK`. For a direct Cargo build against
  a release, set `PUNK` to that command. The private `libexec/punk` reports
  Roc's version.
- **Pinned compiler version:** `ui/.punk/host/build.rs` checks `punk --version`
  against `PINNED_PUNK_VERSION` (strictly requiring `punk-lang v0.1.12` and
  failing on mismatches, dev builds, or unparseable output). `test/ci.sh`
  explicitly passes `PUNK_VERSION_PIN` from `zig-out/bin/punk --version` for
  in-tree builds.
- **Offline build:** depends only on crates vendored by
  `tools/release/vendor-hosts.sh`, so `cargo build --locked --offline` works
  with vendored host crates and no punk installation is needed at runtime.

```sh
cargo test --locked
cargo run --locked -- --settings /tmp/settings.json --workspace .
```
