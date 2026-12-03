# @app@

A terminal app in [punk-lang](https://github.com/eelcoh/punk), with its entry
point in `src/Main.punk` and its settings in `punk.toml`. You need Rust
(<https://rustup.rs>) to build the host.

```
punk run                      # q quits
punk build                    # build/@app@
punk test                     # tests on a simulated terminal
punk fmt src/Main.punk
punk check src/Main.punk
```

The Rust host and its simulation tests are in `.punk/host/`.
`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.
