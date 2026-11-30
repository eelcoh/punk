-- The notes, one row each. `owner` is the `sub` of the token of the user
-- who wrote the note.
CREATE TABLE notes (
    id uuid PRIMARY KEY,
    title text NOT NULL,
    body text NOT NULL,
    created timestamptz NOT NULL,
    owner text NOT NULL
);
