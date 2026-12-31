-- Made by `punk check --schema` from the tables of the program: one version
-- for each change of the tables. The wiring applies each version once, in
-- order, and refuses a version that changed after it was applied. Change
-- the tables in the program, not this file.

-- punk version 1
-- table memberships : member Str, group Str, role Str
-- key memberships : group member
-- policy memberships read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships delete member = NULLIF(current_setting('punk.user_id', true), '')
-- table grants : member Str, group Str, region Str, role Str
-- key grants : region group member
-- enum grants region : North South
-- policy grants read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants delete member = NULLIF(current_setting('punk.user_id', true), '')
CREATE TABLE memberships (
    member text NOT NULL,
    "group" text NOT NULL,
    role text NOT NULL,
    PRIMARY KEY ("group", member)
);
ALTER TABLE memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE memberships FORCE ROW LEVEL SECURITY;
CREATE POLICY memberships_read ON memberships FOR SELECT USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_insert ON memberships FOR INSERT WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_update ON memberships FOR UPDATE USING (member = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_delete ON memberships FOR DELETE USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE TABLE grants (
    member text NOT NULL,
    "group" text NOT NULL,
    region text NOT NULL CONSTRAINT punk__enum_b9b0a81ccf6648a6_834745937fcc8596 CHECK (region IN ('North', 'South')),
    role text NOT NULL,
    PRIMARY KEY (region, "group", member)
);
ALTER TABLE grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE grants FORCE ROW LEVEL SECURITY;
CREATE POLICY grants_read ON grants FOR SELECT USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_insert ON grants FOR INSERT WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_update ON grants FOR UPDATE USING (member = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_delete ON grants FOR DELETE USING (member = NULLIF(current_setting('punk.user_id', true), ''));

-- punk version 2
-- table memberships : member Str, group Str, note Str
-- key memberships : group member
-- policy memberships read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships delete member = NULLIF(current_setting('punk.user_id', true), '')
-- table grants : member Str, group Str, region Str, note Str
-- key grants : region group member
-- enum grants region : North South
-- policy grants read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants delete member = NULLIF(current_setting('punk.user_id', true), '')
DROP POLICY IF EXISTS memberships_read ON memberships;
DROP POLICY IF EXISTS memberships_insert ON memberships;
DROP POLICY IF EXISTS memberships_update ON memberships;
DROP POLICY IF EXISTS memberships_delete ON memberships;
ALTER TABLE memberships NO FORCE ROW LEVEL SECURITY;
ALTER TABLE memberships RENAME COLUMN role TO note;
ALTER TABLE memberships FORCE ROW LEVEL SECURITY;
CREATE POLICY memberships_read ON memberships FOR SELECT USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_insert ON memberships FOR INSERT WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_update ON memberships FOR UPDATE USING (member = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY memberships_delete ON memberships FOR DELETE USING (member = NULLIF(current_setting('punk.user_id', true), ''));
DROP POLICY IF EXISTS grants_read ON grants;
DROP POLICY IF EXISTS grants_insert ON grants;
DROP POLICY IF EXISTS grants_update ON grants;
DROP POLICY IF EXISTS grants_delete ON grants;
ALTER TABLE grants NO FORCE ROW LEVEL SECURITY;
ALTER TABLE grants DROP CONSTRAINT IF EXISTS punk__enum_b9b0a81ccf6648a6_834745937fcc8596;
ALTER TABLE grants RENAME COLUMN role TO note;
ALTER TABLE grants ADD CONSTRAINT punk__enum_b9b0a81ccf6648a6_834745937fcc8596 CHECK (region IN ('North', 'South'));
ALTER TABLE grants FORCE ROW LEVEL SECURITY;
CREATE POLICY grants_read ON grants FOR SELECT USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_insert ON grants FOR INSERT WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_update ON grants FOR UPDATE USING (member = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_delete ON grants FOR DELETE USING (member = NULLIF(current_setting('punk.user_id', true), ''));

-- punk version 3
-- table memberships : member Str, group Str, note Str
-- key memberships : group member
-- policy memberships read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy memberships delete member = NULLIF(current_setting('punk.user_id', true), '')
-- table grants : member Str, group Str, region Str, note Str
-- key grants : region group member
-- enum grants region : North South East
-- policy grants read member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants insert member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants update member = NULLIF(current_setting('punk.user_id', true), '')
-- policy grants delete member = NULLIF(current_setting('punk.user_id', true), '')
DROP POLICY IF EXISTS grants_read ON grants;
DROP POLICY IF EXISTS grants_insert ON grants;
DROP POLICY IF EXISTS grants_update ON grants;
DROP POLICY IF EXISTS grants_delete ON grants;
ALTER TABLE grants NO FORCE ROW LEVEL SECURITY;
ALTER TABLE grants DROP CONSTRAINT IF EXISTS grants_pkey;
ALTER TABLE grants DROP CONSTRAINT IF EXISTS punk__enum_b9b0a81ccf6648a6_834745937fcc8596;
ALTER TABLE grants ADD PRIMARY KEY (region, "group", member);
ALTER TABLE grants ADD CONSTRAINT punk__enum_b9b0a81ccf6648a6_834745937fcc8596 CHECK (region IN ('North', 'South', 'East'));
ALTER TABLE grants FORCE ROW LEVEL SECURITY;
CREATE POLICY grants_read ON grants FOR SELECT USING (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_insert ON grants FOR INSERT WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_update ON grants FOR UPDATE USING (member = NULLIF(current_setting('punk.user_id', true), '')) WITH CHECK (member = NULLIF(current_setting('punk.user_id', true), ''));
CREATE POLICY grants_delete ON grants FOR DELETE USING (member = NULLIF(current_setting('punk.user_id', true), ''));
