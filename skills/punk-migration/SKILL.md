---
name: punk-migration
description: Use when changing a punk table declaration (columns, key, policies) or when punk check reports P405. Covers punk check --schema, migrate functions, and removing them afterwards.
---

# Change a table

The tables in the program are the truth. `schema.sql` next to the app is
their history, written by `punk check --schema`: never edit it by hand. The
wiring applies each new version once, in order, at startup.

## Steps

1. Change the row type (the `type alias` the `table` names) and/or the
   policy lines.
2. `punk check --json App.punk`. A `P405` means the tables now differ from
   `schema.sql`.
3. Decide whether existing rows need a migration:
   - **No migration** for: a new table, a new `Maybe` column (old rows get
     `Nothing`), or a changed policy.
   - **A migration** for anything else: a new non-`Maybe` column, a rename,
     a type change, a removed column.
4. If one is needed, write it next to the table: a function from the old row
   to the new one, run in the database for the rows that are there:

   ```elm
   migrate links
       fn old = { old | createdAt = old.created, owner = "anonymous" }
   ```

   `createdAt = old.created` renames a column. A constant or an expression
   of the old row computes a new one (as in a query: no values from outside).
   An old column that the new row doesn't have is dropped.
5. `punk check --schema App.punk`. It adds the next version to `schema.sql`
   and reports what changed. Read the generated SQL.
6. **Archive the directive.** The same command records explicit `migrate`
   and `remove table` directives in `migrations/NNNN.punk` beside `schema.sql`.
   Once the record and SQL exist, remove the directive from the live module.
   A leftover directive produces `P405`.
7. **Test the rows from before.** Add an `expect!` test that starts at the
   old version and checks what the API shows after the migration:

   ```elm
   expect! "old links get the owner anonymous"
       Sim.migrate! 2
       Sim.sql! "INSERT INTO links (id, url, created) VALUES ('abc', 'https://a.example', to_timestamp(0))"
       Sim.migrate! 3
       Sim.equal! 200 (Sim.request! (Http.request Get "/links/abc")).status
   ```

   `Sim.migrate! n` brings the test's database to version `n` of
   `schema.sql` (before its first request), and `Sim.sql!` runs SQL as the
   owner of the tables, past their policies.
8. Run the skill `punk-check-loop`, then the app's tests
   (`punk test` from the project directory, with `PUNK_TEST_POSTGRES`).

## Rules

- A key may name several columns (`key group member`), in identity order.
  Adding, removing, reordering or replacing components, changing a key's
  type or enum tag set, or switching between single and composite keys
  needs an explicit `migrate`. The generated version drops the old primary
  key and adds the new one. Existing duplicates or nulls make that version
  fail atomically; plan the data transition yourself. A rename preserving
  the ordered component identities stays a rename. Keep old schema history
  unchanged, including its single-column `key` markers.

- Commit `schema.sql` and the generated migration record together with the
  change of the table.
- Never change or remove a version that is already in `schema.sql`: the
  wiring refuses a version that changed after it was applied.
- A host built for an older schema version stops before serving. Plan a
  database restore or a new recovery migration separately from an app rollback.
- Arithmetic in a `migrate` runs in the database, on the rows that are there.
  Strict arithmetic (`[arithmetic]`) doesn't cover it, and a row that
  overflows fails the migration: look at the largest values first.
- Policies are security. Narrowing one (`everyone` to a function of the
  user) is a change of behaviour, so say so in the PR.
