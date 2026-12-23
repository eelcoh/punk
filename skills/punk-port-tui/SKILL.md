---
name: punk-port-tui
description: Use when porting an existing Rust terminal app (TUI) into punk-lang (platform "tui") while keeping native capabilities, safety rules, and main in Rust. Covers inventory, mapping model/update/view and effects to Element + host commands, embedding with a feature flag and restart loop, parity checks on ambit's sim and PTY, and gap reporting.
---

# Port a Rust terminal app to punk

Move a Rust TUI's model, `update`, and `view` into punk (`platform "tui"`,
`Element` + TEA) while the existing Rust binary keeps `main`, CLI parsing,
settings validation, native handles, and safety rules behind the generated
`Commands` trait (ADR 0027, ADR 0028).

Models in this repository:
- `examples/library/`: table view, search input, sorting, marking, and a serial host job with progress.
- `examples/catalog/`: paged host command (streaming results without progress coalescing) and failure recovery.
- `examples/embed/`: existing Rust binary owning `main`, CLI overrides separated from saved file settings, first-run setup, restart loop via host flag, pinned compiler version check, PTY restoration tests, and offline vendored build.

## Steps

1. **Inventory.** Before writing punk code, list everything the Rust TUI does:
   - **Screens & state:** every screen/dialog, model field, selection/scroll
     state, filter/sort mode, and transient status/error banner.
   - **Messages & keys:** every key binding per screen, text-editing shortcut
     (e.g. `Esc`, `Enter`, `Ctrl+U`), paste/resize handling, and timer/tick.
   - **Effects:** every file read/write, directory scan, subprocess, device
     transfer, network call, or settings update — noting whether it answers
     once, streams items, or reports progress and supports cancellation.
   - **Capabilities & safety rules:** every native handle/trait and invariant
     the Rust code enforces (no-overwrite, readback verification, "a refused
     operation writes nothing", path confinement, atomic `.part` + rename).
   - **Gaps:** check the **Gap list** below first. If the app needs an
     unlisted feature, stop and open an issue instead of working around it.

2. **Map the pieces onto punk and Rust.**
   - **Model, `update`, and `view` → punk (`ui/src/Main.punk`):**
     - Split a big screen set into modules next to `ui/src/Main.punk`
       (`View.punk`, `Overlays.punk`, `Commands.punk`, `Theme.punk`).
       They import `Platform.Element`, `Platform.Command`, ... and call
       them as `Main` does; keep `Model` and `Msg` in `Main`, and check the
       whole app with `punk check --json ui/src/Main.punk`.
     - Express screens as a tag union (`type Screen = ...`) rendered with
       `Element`, `Font`, `Background`, `Border`, `Events`, and `Input` (no
       deprecated `View`, no local `.roc` files).
     - Use `Element.table` / `Element.indexedTable` with `shrink`, `px`,
       `fill`, and `fillPortion` columns for aligned lists (header stays pinned
       under `Element.scrollbarY`), instead of padding strings by hand.
     - Use `Element.inFront` (and `behindContent`, `above`, `below`, `onLeft`,
       `onRight`) for dialogs, popups, and dropdowns over a screen instead of
       ratatui `Clear` + popup widgets. A focusable `inFront` overlay traps
       `Tab`/`BackTab` and makes background elements inert, restoring focus
       when closed. Unconsumed keys still reach `Sub.onKey`, so guard global
       shortcuts while a dialog is open (for example, don't let `d = delete`
       or `q = quit` fire behind an open confirmation dialog).
     - Use `Input.text` + `Cmd.focus` + `Events.onKey` for text fields and
       `Element.scrollbarY` + `Element.inView` for scrolling lists.
   - **Effects → host commands & jobs (`ui/punk.toml`, `Platform.Command`):**
     - Declare every command under `[tui.commands]`: `"scope.action" = {}` for
       a single reply, `{ progress = true }` for a job with progress and
       cancel, and `serial = true` when runs must not overlap.
     - Streamed lists (directory scans, search results) use **paged commands**
       that return one page per call and request the next page from `update`
       (`examples/catalog/`), not progress updates (the app only sees the
       newest progress while busy).
     - Treat failures (`Command.Error.Failed`, `BadReply`, `Cancelled`) as
       normal messages: keep the current model, show why, and let a key retry.
   - **Native handles & safety rules → Rust `Commands` handlers:**
     - Keep all filesystem confinement, no-overwrite checks, readback
       verification, atomic writes (`.part` + rename), and "a refused operation
       writes nothing" invariants inside Rust handlers — never rely on the punk
       UI to enforce them.
     - Pass **opaque IDs** (not raw filesystem paths) in command replies and
       requests; the Rust handler validates each ID against current state
       before acting.
     - Never panic inside a handler for expected errors; return `Err(why)` so
       the app displays `Failed why` and stays responsive.
   - **Settings & CLI overrides → separate file values from effective values:**
     - Keep the settings file's own values separate from effective values in
       Rust (`HostState`). Saving a settings screen writes only the fields
       that screen edits back onto the file values, so a one-off CLI flag
       (such as `--workspace`) is never persisted.
     - When a CLI flag overrides a field being edited, tell the user on the
       settings screen that the flag still overrides it for the current run.

3. **Embed one screen at a time.**
   - Keep `main` in the existing Rust binary and depend on the punk app's
     generated `ui/.punk/host/` crate as a library-only path dependency (see
     "Embedding a punk app in your Rust program" in `platforms/tui/README.md`
     and `examples/embed/`).
   - Pin the punk compiler version in `ui/.punk/host/build.rs` so a mismatched
     or unparseable `punk --version` fails loudly before compiling.
   - Restart after saving settings or re-opening native capabilities via an
     outer loop in `main` checking a host `Arc<AtomicBool>` flag set before
     returning `Cmd.quit` — no new quit API is needed.
   - Pass `NO_COLOR`, `COLORTERM`, and `TERM` through
     `punk_tui::Colors::detect_env` in `main` (per no-color.org, non-empty
     `NO_COLOR` resets foreground/background colours while keeping modifiers
     and reversed focus).
   - Wire the punk entry point behind a Cargo feature flag while migrating,
     port **one screen at a time**, and remove the duplicate Rust UI code for
     a screen as soon as it reaches parity.
   - Keep dependencies inside the vendored host graph
     (`tools/release/vendor-hosts.sh`) if the binary needs offline,
     self-contained builds (`cargo build --locked --offline`).

4. **Prove parity.**
   - Add golden screen tests on ambit's sim (`ambit_tui_sim::Sim`) for every
     ported screen, covering initial render, keyboard navigation, sorting,
     filtering, empty/error states, narrow terminal widths, scrolling with a
     pinned header, and command failure/retry paths.
   - Test Rust handler safety rules directly (opaque ID validation, path
     confinement, no-overwrite, readback failure, refused operation leaves disk
     unchanged, CLI overrides not persisted on save).
   - Run the existing program's **PTY suite** against the punk-backed entry
     point and verify terminal restoration (`ICANON | ECHO`, leaving alternate
     screen, disabling bracketed paste, showing cursor) across normal quit,
     save-and-restart, and handler panic (gate any test-only panic hook
     behind a debug-only env var, never a user-facing CLI flag).
   - Switch the default entry point to the punk-backed UI only after sim and
     PTY parity pass for every screen.

5. **Checks before a step is done.**
   - `punk fmt ui/src/Main.punk`
   - `punk check --json ui/src/Main.punk` (0 errors, 0 warnings)
   - `punk check --schema ui/src/Main.punk` (if checking `.punk/capabilities.json` or unused `[tui.commands]`)
   - `cargo fmt --check` on the embedder and `ui/.punk/host` manifests
   - `cargo clippy --locked --all-targets -- -D warnings`
   - `cargo test --locked` (unit tests, sim tests, and PTY tests)
   - Offline build with vendored crates and empty `CARGO_HOME` (when required)

## Gap list

Stop and open an issue on `eelcoh/punk` instead of building a workaround if
the source TUI requires any of these on `platform "tui"`:

- **Mouse input:** click/scroll/hover events are not wired yet; open an issue.
- **`Element.Region`:** landmark/accessibility regions are not yet exposed.
- **Built-in file writes or network access:** `platform "tui"` only provides
  `File.read` and `File.list` inside the app folder; expose writes and network
  calls as host commands in Rust.
- **Custom clipboard / terminal bell / OSC sequences:** not built in; handle
  in Rust or open an issue.
- **Unbounded command payloads or uncoalesced high-rate progress:** replies
  and progress JSON are capped at 64 KiB, and progress coalesces to the newest
  value while the app is busy (use paged commands for lists).

## Rules

- Keep `update`, `view`, and `subscriptions` pure in punk; keep all native
  capabilities and safety invariants in Rust.
- Review every `[tui.commands]` addition explicitly: it is the full contract
  between the punk UI and the Rust host.
- If the port hits an unlisted gap in `platform "tui"`, `Element`, or
  `Command`, file a new issue instead of patching around it inside the app.
