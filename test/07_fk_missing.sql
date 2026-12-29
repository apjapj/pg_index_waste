-- 07_fk_missing.sql: the weekly foreign-key check. A key with no index is reported with a statement;
-- a key covered by a B-tree whose leading columns match, in any order, is not; a partial, invalid,
-- trailing or expression index does not count. Runs in a transaction and rolls back.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(14);

CREATE SCHEMA iw_fk;
CREATE TABLE iw_fk.parent (a integer, b integer, PRIMARY KEY (a, b));
CREATE TABLE iw_fk.solo (id integer PRIMARY KEY);

CREATE TABLE iw_fk.bare (a integer, b integer, FOREIGN KEY (a, b) REFERENCES iw_fk.parent ON DELETE CASCADE);
CREATE TABLE iw_fk.covered (a integer, b integer, FOREIGN KEY (a, b) REFERENCES iw_fk.parent);
CREATE INDEX ON iw_fk.covered (b, a, a);
CREATE TABLE iw_fk.trailing (x integer, a integer, b integer, FOREIGN KEY (a, b) REFERENCES iw_fk.parent);
CREATE INDEX ON iw_fk.trailing (x, a, b);
CREATE TABLE iw_fk.partial (id integer REFERENCES iw_fk.solo);
CREATE INDEX ON iw_fk.partial (id) WHERE id > 0;
CREATE TABLE iw_fk.prefix (a integer, b integer, FOREIGN KEY (a, b) REFERENCES iw_fk.parent);
CREATE INDEX ON iw_fk.prefix (a);
CREATE TABLE iw_fk.hashed (id integer REFERENCES iw_fk.solo);
CREATE INDEX ON iw_fk.hashed USING hash (id);
CREATE TABLE iw_fk.odd ("Mixed Case" integer REFERENCES iw_fk.solo);
CREATE TABLE iw_fk.parted (id integer REFERENCES iw_fk.solo) PARTITION BY RANGE (id);
CREATE TABLE iw_fk.parted_1 PARTITION OF iw_fk.parted FOR VALUES FROM (0) TO (100);
-- Every partition has its own index, the parent has none: covered. One partition has a dropped
-- column first, so its attribute number for the key differs from the parent's.
CREATE TABLE iw_fk.pcov (id integer REFERENCES iw_fk.solo) PARTITION BY RANGE (id);
CREATE TABLE iw_fk.pcov_1 (junk integer, id integer);
ALTER TABLE iw_fk.pcov_1 DROP COLUMN junk;
ALTER TABLE iw_fk.pcov ATTACH PARTITION iw_fk.pcov_1 FOR VALUES FROM (0) TO (100);
CREATE TABLE iw_fk.pcov_2 PARTITION OF iw_fk.pcov FOR VALUES FROM (100) TO (200);
CREATE INDEX ON iw_fk.pcov_1 (id);
CREATE INDEX ON iw_fk.pcov_2 (id);

CREATE TEMP TABLE r AS SELECT * FROM index_waste_fk_missing() WHERE schema_name = 'iw_fk';

SELECT is(
    (SELECT array_agg(table_name::text ORDER BY table_name) FROM r),
    ARRAY['bare', 'odd', 'parted', 'partial', 'prefix', 'trailing'],
    'unindexed, trailing, prefix-only and partial cases are reported; covered and hash are not'
);
SELECT is(
    (SELECT command FROM r WHERE table_name = 'bare'),
    'CREATE INDEX CONCURRENTLY ON iw_fk.bare (a, b);',
    'the statement names the foreign-key columns in key order'
);
SELECT is(
    (SELECT command FROM r WHERE table_name = 'odd'),
    'CREATE INDEX CONCURRENTLY ON iw_fk.odd ("Mixed Case");',
    'identifiers are quoted'
);
SELECT ok((SELECT command IS NULL FROM r WHERE table_name = 'parted'), 'a partitioned table gets no statement');
SELECT ok(
    (SELECT bool_or(x LIKE '%1 of 1 partitions have no usable index (iw_fk.parted_1)%') FROM r, unnest(reasons) x WHERE table_name = 'parted'),
    'the partitioned row names the partitions without an index'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM r WHERE table_name LIKE 'pcov%'),
    'a partitioned table whose every partition has an index is not reported'
);
CREATE INDEX ON iw_fk.parted (id);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM index_waste_fk_missing() WHERE schema_name = 'iw_fk' AND table_name = 'parted'),
    'a partitioned index on the parent covers the table'
);
SELECT is((SELECT count(*)::int FROM r WHERE table_name LIKE 'parted%'), 1, 'a partition is not reported again');
SELECT is((SELECT on_delete FROM r WHERE table_name = 'bare'), 'cascade', 'the delete action is reported');
SELECT ok(
    (SELECT bool_or(x LIKE 'ON DELETE CASCADE%') FROM r, unnest(reasons) x WHERE table_name = 'bare'),
    'a cascading key says each parent delete scans the table'
);
SELECT ok(
    (SELECT bool_or(x LIKE '%does not count: partial%') FROM r, unnest(reasons) x WHERE table_name = 'partial'),
    'a partial index on the columns is named and not counted'
);
SELECT ok(
    (SELECT bool_or(x LIKE '%never deleted or changed%') FROM r, unnest(reasons) x WHERE table_name = 'bare'),
    'every row says the index may buy nothing'
);
SELECT is((SELECT referenced_table FROM r WHERE table_name = 'bare'), 'iw_fk.parent', 'the referenced table is schema-qualified');

-- An invalid index does not count either.
UPDATE pg_index SET indisvalid = false
 WHERE indexrelid = (SELECT indexrelid FROM pg_index WHERE indrelid = 'iw_fk.covered'::regclass);
SELECT ok(
    EXISTS (SELECT 1 FROM index_waste_fk_missing() WHERE schema_name = 'iw_fk' AND table_name = 'covered'),
    'an invalid index on the columns does not count'
);

SELECT * FROM finish();
ROLLBACK;
