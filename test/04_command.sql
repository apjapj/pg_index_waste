-- 04_command.sql: Stage 4 Act. One reviewed statement per candidate, never executed. Constraint
-- indexes, uncertain invalid rows, partitioned indexes and non-measured bloat get no statement.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DROP SCHEMA IF EXISTS iw_odd CASCADE;
DROP TABLE IF EXISTS iw_cmd_part CASCADE;
DROP TABLE IF EXISTS iw_cmd_invalid CASCADE;
DROP TABLE IF EXISTS iw_cmd_no_scan CASCADE;
DROP TABLE IF EXISTS iw_cmd_pk CASCADE;
DROP TABLE IF EXISTS iw_cmd_dup CASCADE;

CREATE SCHEMA iw_odd;
CREATE TABLE iw_odd."odd table" (id integer PRIMARY KEY, v integer);
INSERT INTO iw_odd."odd table" VALUES (1, 1), (2, 2);
CREATE INDEX "odd index" ON iw_odd."odd table" (v);

CREATE TABLE iw_cmd_dup (id integer, v integer);
CREATE INDEX iw_cmd_dup_a ON iw_cmd_dup (v);
CREATE INDEX iw_cmd_dup_b ON iw_cmd_dup (v);

CREATE TABLE iw_cmd_pk (id integer PRIMARY KEY, v integer);
INSERT INTO iw_cmd_pk VALUES (1, 1);

CREATE TABLE iw_cmd_no_scan (id integer, v integer);
CREATE INDEX iw_cmd_no_scan_idx ON iw_cmd_no_scan (v);

CREATE TABLE iw_cmd_invalid (id integer);
INSERT INTO iw_cmd_invalid VALUES (1), (1);
SELECT dblink_connect('iw_cmd_bad', format('dbname=%s application_name=iw_cmd_build', current_database()));
DO $do$
BEGIN
  BEGIN
    PERFORM dblink_exec('iw_cmd_bad', 'CREATE UNIQUE INDEX CONCURRENTLY iw_cmd_invalid_idx ON iw_cmd_invalid (id)');
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END
$do$;
SELECT dblink_disconnect('iw_cmd_bad');

CREATE TABLE iw_cmd_part (id integer) PARTITION BY RANGE (id);
CREATE TABLE iw_cmd_part_1 PARTITION OF iw_cmd_part FOR VALUES FROM (0) TO (10);
CREATE INDEX iw_cmd_part_idx ON iw_cmd_part (id);

BEGIN;

SELECT plan(16);

SELECT ok(
  to_regprocedure('public.index_waste_command(interval, boolean)') IS NOT NULL
  AND to_regprocedure('public.index_waste_command(oid)') IS NOT NULL,
  'the Stage 4 command functions exist'
);

SELECT ok(
  (SELECT command LIKE 'REINDEX INDEX CONCURRENTLY%'
     FROM index_waste_command() WHERE index_name = 'iw_cmd_invalid_idx'),
  'an invalid index gets a concurrent reindex statement'
);

SELECT ok(
  (SELECT command LIKE 'DROP INDEX CONCURRENTLY%'
     FROM index_waste_command() WHERE kind = 'exact duplicate'),
  'an exact duplicate gets a concurrent drop statement'
);

SELECT ok(
  (SELECT position(w.duplicate_of in c.command) = 0
     FROM index_waste_command() c
     JOIN index_waste() w
       ON w.schema_name = c.schema_name AND w.index_name = c.index_name
    WHERE c.kind = 'exact duplicate'),
  'the duplicate statement names the non-keeper, not the keeper'
);

SELECT is(
  (SELECT command FROM index_waste_command() WHERE index_name = 'iw_cmd_pk_pkey'),
  NULL::text,
  'a constraint-owned index gets no statement'
);

SELECT ok(
  (SELECT loses LIKE '%constraint%' FROM index_waste_command() WHERE index_name = 'iw_cmd_pk_pkey'),
  'the constraint refusal names the owning constraint'
);

SELECT is(
  (SELECT command FROM index_waste_command() WHERE index_name = 'iw_cmd_no_scan_idx'),
  NULL::text,
  'a no-scan index is review-only by default'
);

SELECT ok(
  (SELECT loses LIKE '%review-only%' FROM index_waste_command() WHERE index_name = 'iw_cmd_no_scan_idx'),
  'the default no-scan row says review-only'
);

SELECT ok(
  (SELECT command LIKE 'DROP INDEX CONCURRENTLY%'
     FROM index_waste_command('30 days', true) WHERE index_name = 'iw_cmd_no_scan_idx'),
  'the explicit opt-in prints a no-scan drop statement'
);

SELECT is(
  (SELECT command FROM index_waste_command('30 days', true) WHERE index_name = 'iw_cmd_pk_pkey'),
  NULL::text,
  'the opt-in never offers a constraint index'
);

SELECT is(
  (SELECT command FROM index_waste_command('30 days', true) WHERE index_name = 'odd index'),
  'DROP INDEX CONCURRENTLY iw_odd."odd index";'::text,
  'odd names are schema-qualified and quoted'
);

SELECT ok(
  to_regclass('iw_cmd_dup_a') IS NOT NULL
  AND to_regclass('iw_cmd_dup_b') IS NOT NULL
  AND to_regclass('iw_cmd_invalid_idx') IS NOT NULL
  AND EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'iw_cmd_pk_pkey'),
  'selecting the commands did not execute any statement'
);

SELECT is(
  (SELECT count(*) FROM (
     (SELECT * FROM index_waste_command())
     EXCEPT
     (SELECT * FROM index_waste_command())
   ) s),
  0::bigint,
  'the dry-run output is deterministic for the same fixture'
);

SELECT is(
  (SELECT command FROM index_waste_command('30 days', true) WHERE index_name = 'iw_cmd_part_idx'),
  NULL::text,
  'a partitioned parent index gets no statement'
);

SELECT ok(
  CASE WHEN to_regprocedure('pgstatindex(regclass)') IS NULL
       THEN (SELECT command IS NULL AND loses LIKE '%pgstattuple%'
               FROM index_waste_command('iw_cmd_dup_a'::regclass::oid))
       ELSE (SELECT command LIKE 'REINDEX INDEX CONCURRENTLY%'
               FROM index_waste_command('iw_cmd_dup_a'::regclass::oid))
  END,
  'the bloat overload prints a reindex only when the measurement exists'
);

SELECT ok(
  (SELECT loses LIKE '%standby%'
     FROM index_waste_command('30 days', true) WHERE index_name = 'iw_cmd_no_scan_idx'),
  'the no-scan command names the standby limitation'
);

SELECT * FROM finish();
ROLLBACK;

DROP SCHEMA IF EXISTS iw_odd CASCADE;
DROP TABLE IF EXISTS iw_cmd_part CASCADE;
DROP TABLE IF EXISTS iw_cmd_invalid CASCADE;
DROP TABLE IF EXISTS iw_cmd_no_scan CASCADE;
DROP TABLE IF EXISTS iw_cmd_pk CASCADE;
DROP TABLE IF EXISTS iw_cmd_dup CASCADE;
