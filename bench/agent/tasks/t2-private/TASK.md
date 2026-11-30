# Private notes

A note can be private: only its owner sees it. A note gets a field `private`, `true` or
`false`.

- `POST /notes` accepts an optional field `"private"`, a boolean. Without it, the new note is
  not private. A `"private"` that is not a boolean is a 400 with `{"error": "..."}`.
- Every note in a response (`POST /notes`, `GET /notes`, `GET /notes/<id>`) has `"private"`.
- `GET /notes` and `GET /notes/<id>` still work without a token, and now also accept one
  (`Authorization: Bearer <token>`, as for writing). Without a token, or with the token of
  someone else, a private note is not in the list of `GET /notes`, and `GET /notes/<id>` of
  it is a 404, the same as for a note that isn't there. Its owner sees it as before.
- A request that has an `Authorization` header with a token that isn't valid is a 401 with
  `{"error": "this needs a valid token"}`, also when reading.
- The notes that exist before this change are not private, and everything else about them
  stays the same.

Everything the API did before still works the same.
