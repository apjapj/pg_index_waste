-- 02_duplicates_bloat.sql: exact duplicate groups, the differences that must not group, partitioned
-- separation, and the opt-in bloat measurement with and without pgstattuple.
CREATE EXTENSION IF NOT EXISTS pgtap;

DROP TABLE IF EXISTS iw_part CASCADE;
DROP TABLE IF EXISTS iw_diff CASCADE;
DROP TABLE IF EXISTS iw_dup CASCADE;

CREATE TABLE iw_dup (id integer, v integer, note text);
CREATE INDEX iw_dup_a ON iw_dup (v);
CREATE INDEX iw_dup_b ON iw_dup (v);

CREATE TABLE iw_diff (id integer, v integer, note text);
CREATE INDEX iw_pred_a ON iw_diff (v) WHERE v > 0;
CREATE INDEX iw_pred_b ON iw_diff (v) WHERE v > 10;
CREATE INDEX iw_expr_a ON iw_diff (lower(note));
CREATE INDEX iw_expr_b ON iw_diff (upper(note));
CREATE INDEX iw_op_a ON iw_diff (note text_pattern_ops);
CREATE INDEX iw_op_b ON iw_diff (note varchar_pattern_ops);
CREATE INDEX iw_coll_a ON iw_diff (note COLLATE "C");
CREATE INDEX iw_coll_b ON iw_diff (note);
CREATE INDEX iw_inc_a ON iw_diff (v) INCLUDE (note);
CREATE INDEX iw_inc_b ON iw_diff (v) INCLUDE (id);

CREATE TABLE iw_part (id integer) PARTITION BY RANGE (id);
CREATE TABLE iw_part_1 PARTITION OF iw_part FOR VALUES FROM (0) TO (10);
CREATE INDEX iw_part_idx ON iw_part (id);

BEGIN;

SELECT plan(10);

SELECT is(
  (SELECT count(*) FROM index_waste() WHERE kind = 'exact duplicate'),
  1::bigint,
  'the identical pair yields one duplicate side'
);
SELECT is(
  (SELECT duplicate_of FROM index_waste() WHERE kind = 'exact duplicate'),
  'iw_dup_a'::name,
  'the duplicate names the preferred keeper'
);
SELECT ok(
  (SELECT drop_candidate FROM index_waste() WHERE kind = 'exact duplicate'),
  'a non-constraint duplicate is actionable'
);
SELECT ok(
  (SELECT 'an exact duplicate of iw_dup_a exists; keep the preferred side' = ANY(reasons)
     FROM index_waste() WHERE kind = 'exact duplicate'),
  'the duplicate reason names the keeper'
);
SELECT is(
  (SELECT count(*) FROM index_waste()
    WHERE index_name IN ('iw_pred_a','iw_pred_b','iw_expr_a','iw_expr_b',
                         'iw_op_a','iw_op_b','iw_coll_a','iw_coll_b',
                         'iw_inc_a','iw_inc_b')
      AND kind = 'exact duplicate'),
  0::bigint,
  'predicate, expression, opclass, collation and INCLUDE differences are not duplicates'
);
SELECT is(
  (SELECT count(*) FROM index_waste()
    WHERE index_name IN ('iw_part_idx','iw_part_1_id_idx')
      AND kind = 'exact duplicate'),
  0::bigint,
  'partition parent and child are not duplicates'
);
SELECT is(
  (SELECT count(*) FROM index_waste_text()),
  (SELECT count(*) FROM index_waste()),
  'the text reader renders the duplicate findings'
);
SELECT is(
  (SELECT measured FROM index_waste_bloat('iw_dup_a'::regclass)),
  (pg_catalog.to_regprocedure('pgstatindex(regclass)') IS NOT NULL),
  'measurement is available exactly when pgstattuple is installed'
);
SELECT ok(
  CASE WHEN pg_catalog.to_regprocedure('pgstatindex(regclass)') IS NULL
       THEN (SELECT NOT measured AND reason LIKE '%pgstattuple%'
               FROM index_waste_bloat('iw_dup_a'::regclass))
       ELSE (SELECT measured AND leaf_fragmentation IS NOT NULL
               FROM index_waste_bloat('iw_dup_a'::regclass))
  END,
  'without pgstattuple the bloat row is not measured with the reason'
);
SELECT is(
  (SELECT count(*) FROM index_waste_bloat(0::oid)),
  1::bigint,
  'a missing index still returns one not-established measurement row'
);

SELECT * FROM finish();
ROLLBACK;

DROP TABLE IF EXISTS iw_part CASCADE;
DROP TABLE IF EXISTS iw_diff CASCADE;
DROP TABLE IF EXISTS iw_dup CASCADE;
