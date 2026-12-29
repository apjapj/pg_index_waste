-- 01_index_waste.sql: invalid and no-scan findings, with every reason the no-scan claim may be
-- wrong. The invalid index comes from a failed concurrent unique build in a dblink session.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DROP TABLE IF EXISTS iw_invalid CASCADE;
DROP TABLE IF EXISTS iw_child CASCADE;
DROP TABLE IF EXISTS iw_parent CASCADE;
DROP TABLE IF EXISTS iw_t CASCADE;

CREATE TABLE iw_t (id integer PRIMARY KEY, v integer, note text);
INSERT INTO iw_t VALUES (1, 1, 'a'), (2, 2, 'b'), (3, 1001, 'c');
CREATE INDEX iw_no_scan ON iw_t (note);
CREATE INDEX iw_partial ON iw_t (v) WHERE v > 1000;
CREATE INDEX iw_expression ON iw_t (lower(note));
CREATE TABLE iw_parent (id integer PRIMARY KEY);
CREATE TABLE iw_child (id integer, pid integer REFERENCES iw_parent(id));
INSERT INTO iw_parent VALUES (1);
INSERT INTO iw_child VALUES (1, 1);
CREATE INDEX iw_child_pid ON iw_child (pid);

CREATE TABLE iw_invalid (id integer);
INSERT INTO iw_invalid VALUES (1), (1);
SELECT dblink_connect('iw_bad', format('dbname=%s application_name=iw_build', current_database()));
DO $do$
BEGIN
  BEGIN
    PERFORM dblink_exec('iw_bad', 'CREATE UNIQUE INDEX CONCURRENTLY iw_invalid_idx ON iw_invalid (id)');
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END
$do$;
SELECT dblink_disconnect('iw_bad');

BEGIN;

SELECT plan(15);

SELECT is(
  (SELECT count(*) FROM index_waste() WHERE index_name = 'iw_no_scan'),
  1::bigint,
  'a zero-scan index is a finding'
);
SELECT is(
  (SELECT kind FROM index_waste() WHERE index_name = 'iw_no_scan'),
  'no scans recorded',
  'the zero-scan row is a candidate, not unused'
);
SELECT is(
  (SELECT drop_candidate FROM index_waste() WHERE index_name = 'iw_no_scan'),
  false,
  'a zero-scan index is not an automatic drop candidate'
);
SELECT ok(
  (SELECT 'index use on a standby is not visible from the primary' = ANY(reasons)
     FROM index_waste() WHERE index_name = 'iw_no_scan'),
  'the standby invisibility reason is named'
);
SELECT ok(
  (SELECT 'a partial or expression index is used only when its predicate or expression matches' = ANY(reasons)
     FROM index_waste() WHERE index_name = 'iw_partial'),
  'a partial index carries the predicate reason'
);
SELECT ok(
  (SELECT 'a partial or expression index is used only when its predicate or expression matches' = ANY(reasons)
     FROM index_waste() WHERE index_name = 'iw_expression'),
  'an expression index carries the expression reason'
);
SELECT ok(
  (SELECT 'the table is small; the planner may choose a sequential scan' = ANY(reasons)
     FROM index_waste() WHERE index_name = 'iw_no_scan'),
  'a small table carries the small-table reason'
);
SELECT ok(
  (SELECT 'a foreign-key cascade may use the index' = ANY(reasons)
     FROM index_waste() WHERE index_name = 'iw_child_pid'),
  'a referencing index carries the foreign-key reason'
);
SELECT is(
  (SELECT kind FROM index_waste() WHERE index_name = 'iw_t_pkey'),
  'enforces a rule',
  'a primary-key index is classified as enforcing a rule'
);
SELECT is(
  (SELECT drop_candidate FROM index_waste() WHERE index_name = 'iw_t_pkey'),
  false,
  'a constraint index is never a drop candidate'
);
SELECT is(
  (SELECT kind FROM index_waste() WHERE index_name = 'iw_invalid_idx'),
  'invalid',
  'a failed concurrent build is classified as invalid'
);
SELECT is(
  (SELECT certainty FROM index_waste() WHERE index_name = 'iw_invalid_idx'),
  'certain',
  'the invalid classification is certain when no build is visible'
);
SELECT is(
  (SELECT drop_candidate FROM index_waste() WHERE index_name = 'iw_invalid_idx'),
  true,
  'the invalid index is actionable'
);
SELECT is(
  (SELECT count(*) FROM index_waste_text()),
  (SELECT count(*) FROM index_waste()),
  'the text reader renders every finding'
);
SELECT is(
  (SELECT count(*) FROM index_waste()
    WHERE index_name IN ('iw_no_scan','iw_partial','iw_expression','iw_child_pid')
      AND certainty = 'not established'),
  4::bigint,
  'every no-scan finding is not established'
);

SELECT * FROM finish();
ROLLBACK;

DROP TABLE IF EXISTS iw_invalid CASCADE;
DROP TABLE IF EXISTS iw_child CASCADE;
DROP TABLE IF EXISTS iw_parent CASCADE;
DROP TABLE IF EXISTS iw_t CASCADE;
