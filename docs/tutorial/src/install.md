# Install punk on a Mac

You need a terminal (Terminal.app is fine) and an internet connection. Prebuilt
releases support **macOS on Apple silicon** and **Linux (x86-64 and arm64)**. On
Linux, use your package manager instead of Homebrew; the rest is the same.

Prebuilt releases are not published for Intel Macs (`macos-x86_64`), and Apple
silicon builds cannot run on Intel hardware. On an Intel Mac, build punk from
source using Zig 0.17.1 and Rust (`zig build` and `sh test/setup.sh`); see
[Build the compiler from source](https://github.com/eelcoh/punk#build-the-compiler-from-source).

## punk

```sh
curl -fsSL https://raw.githubusercontent.com/eelcoh/punk/main/install.sh | sh
```

This downloads the latest release, checks it against its `SHA256SUMS`, and
puts it in `~/.punk`: the compiler, the platforms (`cli`, `server`, `tui`),
the `json` package, the skills for agents and the language reference
`llms.txt`. The command `punk` is linked into `~/.local/bin`. If that folder
is not on your `PATH` yet, the script says so. Add it to `~/.zshrc`:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
```

Check it:

```sh
punk version
# punk-lang v0.1.10
```

To update later, run the same `curl` line again. Each version gets its own
folder in `~/.punk/versions`, and `~/.punk/current` is the one you use.

## VS Code and the punk extension

Install VS Code from <https://code.visualstudio.com>, open it, and run
**Shell Command: Install 'code' command in PATH** from the command palette
(⇧⌘P), so that `code` works in the terminal.

The extension gives you highlighting, `punk fmt` when you save, and the
compiler's problems in the editor. Download `punk-lang-<version>.vsix` from
the [latest release](https://github.com/eelcoh/punk/releases/latest) and
install it:

```sh
code --install-extension ~/Downloads/punk-lang-*.vsix
```

(Once the extension is on the Marketplace, searching for **punk-lang** in
the Extensions view does the same.)

## Choose the tools for your project

CLI apps and packages use the punk release. Server and TUI apps also use
the Rust toolchain pinned in the generated `.punk/host/rust-toolchain.toml`.
On macOS, those hosts need Apple's linker. If it is missing, run
`xcode-select --install`.

From the project directory:

```sh
punk doctor
punk setup
```

`doctor` reports missing tools and their fixes. `setup` shows the commands
and asks before running them. For deployment, add `--hermit` to check
Hermit Rust std and QEMU or `--docker` to check Docker.

Contributors building the compiler need Zig 0.17.1. For host-only changes,
use Rust and set `PUNK=/absolute/path/to/punk` when running Cargo in the
host directory to use an installed punk release.

## Postgres

With [Homebrew](https://brew.sh):

```sh
brew install postgresql@17
brew services start postgresql@17
echo "export PATH=\"$(brew --prefix postgresql@17)/bin:\$PATH\"" >> ~/.zshrc
source ~/.zshrc
```

`brew services` starts Postgres now and whenever you log in. The third line
puts Postgres' commands (`psql`, `createdb`, `createuser`) on your `PATH`:
Homebrew leaves a versioned Postgres out of it. Homebrew makes
you a database user with your own Mac user name, so `psql postgres` works
without a password.

That's everything. Next: [a new app](new-app.md).
