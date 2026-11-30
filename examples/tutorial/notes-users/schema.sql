-- Made by `punk check --schema` from the tables of the program: one version
-- for each change of the tables. The wiring applies each version once, in
-- order, and refuses a version that changed after it was applied. Change
-- the tables in the program, not this file.

-- punk version 1
-- table notes : id Uuid key, title Str, body Str
-- policy notes read true
-- policy notes insert true
-- policy notes update true
-- policy notes delete true
CREATE TABLE notes (
    id uuid PRIMARY KEY,
    title text NOT NULL,
    body text NOT NULL
);
ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE notes FORCE ROW LEVEL SECURITY;
CREATE POLICY notes_read ON notes FOR SELECT USING (true);
CREATE POLICY notes_insert ON notes FOR INSERT WITH CHECK (true);
CREATE POLICY notes_update ON notes FOR UPDATE USING (true) WITH CHECK (true);
CREATE POLICY notes_delete ON notes FOR DELETE USING (true);

-- punk version 2
-- table notes : id Uuid key, title Str, body Str, created Posix
-- policy notes read true
-- policy notes insert true
-- policy notes update true
-- policy notes delete true
DROP POLICY IF EXISTS notes_read ON notes;
DROP POLICY IF EXISTS notes_insert ON notes;
DROP POLICY IF EXISTS notes_update ON notes;
DROP POLICY IF EXISTS notes_delete ON notes;
ALTER TABLE notes NO FORCE ROW LEVEL SECURITY;
ALTER TABLE notes ADD COLUMN created timestamptz;
UPDATE notes SET created = to_timestamp(0::double precision / 1000);
ALTER TABLE notes ALTER COLUMN created SET NOT NULL;
ALTER TABLE notes FORCE ROW LEVEL SECURITY;
CREATE POLICY notes_read ON notes FOR SELECT USING (true);
CREATE POLICY notes_insert ON notes FOR INSERT WITH CHECK (true);
CREATE POLICY notes_update ON notes FOR UPDATE USING (true) WITH CHECK (true);
CREATE POLICY notes_delete ON notes FOR DELETE USING (true);

-- punk version 3
-- table notes : id Uuid key, title Str, body Str, created Posix, owner Str
-- policy notes read true
-- policy notes insert owner = NULLIF(current_setting('punk.user_id', true), '')
-- policy notes update owner = NULLIF(current_setting('punk.user_id', true), '')
-- policy notes delete owner = NULLIF(current_setting('punk.user_id', true), '')
DROP POLICY IF EXISTS notes_read ON notes;
DROP POLICY IF EXISTS notes_insert ON notes;
DROP POLICY IF EXISTS notes_update ON notes;
DROP POLICY IF EXISTS notes_delete ON notes;
ALTER TABLE notes NO FORCE ROW LEVEL SECURITY;
ALTER TABLE notes ADD COLUMN owner text;
UPDATE notes SET owner = '';
ALTER TABLE notes ALTER COLUMN owner SET NOT NULL;
ALTER TABLE notes FORCE ROW LEVEL SECURITY;
CREATE POLICY notes_read ON notes FOR SELECT USING (true);
CREATE POLICY notes_insert ON notes FOR INSERT WITH CHECK (owner = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY notes_update ON notes FOR UPDATE USING (owner = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (owner = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY notes_delete ON notes FOR DELETE USING (owner = NULLIF(current_setting('punk.user_id', true), ''));
