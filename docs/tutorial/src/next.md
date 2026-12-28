# Next steps

You have a JSON API with a database, migrations, users with tokens, tests,
simulations,
a container and a unikernel.
Some things to try next:

- **Change a note.** Add `PUT /notes/<id>`. Ask your agent: with the skill
  `punk-endpoint` it adds the route, a decoder for the body, the query and a
  test, and runs the check loop until it is clean.
- **More about users.** [`examples/notes`](https://github.com/eelcoh/punk/tree/main/examples/notes)
  has policies that look at more than the owner (public notes, pinned
  notes), joins, and transactions as a user (`Db.transactionAs!`).
- **The language.** `~/.punk/current/share/punk/llms.txt` is the whole
  reference: syntax, the standard library, the platforms, the query
  language, and what each error code means.
- **Port an existing API.** [Coming from another language](porting.md) maps
  Go, Node/TypeScript, Flask, Rust, Gleam, and Roc APIs onto punk, and pairs
  with the `punk-port-api` agent skill.

Next in this tutorial: [a terminal app](tui.md) on the `tui` platform, and
[a web page](browser.md) on the `browser` platform. When they belong
together, put them [in one repository](workspace.md) with the code they
share.
