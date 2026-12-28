# Agent skills for punk-lang

Skills for coding agents (Claude Code, Codex, and others that read
`SKILL.md`), one per kind of task. `src/punk/llms.txt` is the reference for
the language. A skill is the recipe for one task, with the commands and
the checks that show the task is done.

| Skill | When |
|---|---|
| [`punk-check-loop`](punk-check-loop/SKILL.md) | writing or changing any `.punk` file: fmt, check, fix, repeat |
| [`punk-endpoint`](punk-endpoint/SKILL.md) | adding an HTTP endpoint to a server app |
| [`punk-migration`](punk-migration/SKILL.md) | changing a `table`: columns, renames, policies |
| [`punk-port-api`](punk-port-api/SKILL.md) | porting an HTTP JSON API from Go, Node, Flask, Rust, Gleam, or Roc to punk |
| [`punk-port-tui`](punk-port-tui/SKILL.md) | porting an existing Rust terminal app (TUI) into punk while keeping native capabilities and `main` in Rust |
| [`punk-browser-app`](punk-browser-app/SKILL.md) | an `Element` app as a web page (the `browser` platform): WebAssembly plus a fixed DOM shim |
| [`punk-workspace`](punk-workspace/SKILL.md) | several apps in one repository with the libraries they share: the commands at the root, a change in the contract, a new member |
| [`punk-text-module`](punk-text-module/SKILL.md) | a pure text-to-text function as WebAssembly for JavaScript (a VS Code extension, Node, a web page) |
| [`punk-tui-screen`](punk-tui-screen/SKILL.md) | adding a screen or a key to a terminal app |
| [`punk-tui-host-command`](punk-tui-host-command/SKILL.md) | letting the program that runs a terminal app do work for it: a host command, or a job with progress |

To use them in a project, copy (or link) the folders into the agent's skill
folder, such as `.claude/skills/` for Claude Code. `templates/<platform>/AGENTS.md`
is a starting `AGENTS.md` for a new app on each platform.
