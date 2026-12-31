# Composite memberships in punk-lang

Two members can belong to the same group, and one member can belong to
several groups. `key group member` makes the database enforce each pair's
identity. Row fields deliberately have another order. `Db.byKey` takes a
closed named record and works with `first`, `update` and `delete`.

The `grants` table has three components, including an imported closed enum
and an imported nominal member id. Enums store constructor names with a
CHECK constraint; `Db.insertIfNew` keeps its conflict/no-op behavior.

The API uses the `x-user` header as the member id. This demonstration
expects a trusted proxy to supply that header. Possessing another member's
key does not grant access: the table policies still filter reads and
changes, and reject inserts for another member. The editable `note` is
personal text, never a role or permission. Neither table grants authority:
production membership writes need a separate authority check before an
invitation or membership is created. This example demonstrates identity
and row ownership only. Version 2 removes the earlier `role` column while
preserving the existing schema history.

```sh
punk fmt src/Main.punk
punk check --schema src/Main.punk
PUNK_TEST_POSTGRES=postgres://localhost/memberships punk test
```

Each test gets its own database schema. The tests cover full-key CRUD,
duplicates, policy isolation and enum/nominal roundtrips. The generated
manifest uses query IR v2; rebuild with a server host from v0.1.13 or newer.

For a local server, set `DATABASE_OWNER_URL` (the table owner),
`DATABASE_URL` (the app's non-superuser role) and `PORT`, then `punk run`.
For example:

```sh
curl -X POST -H 'x-user: ada' --data "first note" localhost:8080/memberships/team/ada
curl -H 'x-user: ada' localhost:8080/memberships/team/ada
curl -X PUT -H 'x-user: ada' --data "updated note" localhost:8080/memberships/team/ada
curl -X DELETE -H 'x-user: ada' localhost:8080/memberships/team/ada
```
