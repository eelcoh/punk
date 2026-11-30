# Pinned notes

Notes can be pinned. A note gets a field `pinned`, `true` or `false`.

- `POST /notes` accepts an optional field `"pinned"`, a boolean. Without it, the new note is
  not pinned. A `"pinned"` that is not a boolean is a 400 with `{"error": "..."}`.
- Every note in a response (`POST /notes`, `GET /notes`, `GET /notes/<id>`) has `"pinned"`.
- `PUT /notes/<id>/pin` pins a note and `DELETE /notes/<id>/pin` unpins it. Both answer 200
  with the note as it is now, and doing it twice is fine. Only the owner of a note may pin or
  unpin it: without a valid token it is a 401 with `{"error": "this needs a valid token"}`,
  and someone else's note, or a note that isn't there, is a 404.
- `GET /notes` lists the pinned notes first, newest first, and then the other notes, newest
  first.
- The notes that exist before this change are not pinned, and everything else about them
  stays the same.

Everything the API did before still works the same.
