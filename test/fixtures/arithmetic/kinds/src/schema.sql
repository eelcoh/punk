-- Made by `punk check --schema` from the tables of the program: one version
-- for each change of the tables. The wiring applies each version once, in
-- order, and refuses a version that changed after it was applied. Change
-- the tables in the program, not this file.

-- punk version 1
-- table items : id Int key, price Int
-- policy items read true
-- policy items insert true
-- policy items update true
-- policy items delete true
CREATE TABLE items (
    id bigint PRIMARY KEY,
    price bigint NOT NULL
);
ALTER TABLE items ENABLE ROW LEVEL SECURITY;
ALTER TABLE items FORCE ROW LEVEL SECURITY;
CREATE POLICY items_read ON items FOR SELECT USING (true);
CREATE POLICY items_insert ON items FOR INSERT WITH CHECK (true);
CREATE POLICY items_update ON items FOR UPDATE USING (true) WITH CHECK (true);
CREATE POLICY items_delete ON items FOR DELETE USING (true);

-- punk version 2
-- table items : id Int key, price Int
-- policy items read true
-- policy items insert true
-- policy items update true
-- policy items delete true
-- table counts : id Int key, amount Int
-- policy counts read true
-- policy counts insert true
-- policy counts update true
-- policy counts delete true
CREATE TABLE counts (
    id bigint PRIMARY KEY,
    amount bigint NOT NULL
);
ALTER TABLE counts ENABLE ROW LEVEL SECURITY;
ALTER TABLE counts FORCE ROW LEVEL SECURITY;
CREATE POLICY counts_read ON counts FOR SELECT USING (true);
CREATE POLICY counts_insert ON counts FOR INSERT WITH CHECK (true);
CREATE POLICY counts_update ON counts FOR UPDATE USING (true) WITH CHECK (true);
CREATE POLICY counts_delete ON counts FOR DELETE USING (true);
