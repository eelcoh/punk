# @app@

A command-line program in [punk-lang](https://github.com/eelcoh/punk).

```
punk run                      # run the app
punk run -- Ada               # Hello, Ada!
punk build                    # build/@app@
punk test src/Main.punk       # run its expect tests
punk fmt src/Main.punk        # format it
punk check src/Main.punk      # check it, without running
```

Read startup arguments from `main!`'s `List Str` parameter.
The starter also handles `punk run -- --name Ada`.
To supply a setting, run `PUNK_ENV_GREETING=Hello punk run -- Ada` and
read it with `Env.get! "GREETING"` after `import Platform.Env`.

`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.
