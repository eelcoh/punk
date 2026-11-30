# Rules for titles

The title of a new note has to follow these rules.

- The title is stored without the whitespace (spaces, tabs, newlines) at its start and end.
- After that, a title has 1 to 100 characters. Otherwise `POST /notes` is a 400 with
  `{"error": "..."}` and nothing is stored.
- A user can't have two notes with the same title (after removing the whitespace; upper and
  lower case count as different). The second `POST /notes` with that title is a 409 with
  `{"error": "..."}` and nothing is stored. Different users may use the same title, and after a
  note is deleted, its owner can use its title again.
- The notes that exist before this change keep their titles exactly as they are, even when
  they break these rules.

Everything the API did before still works the same.
