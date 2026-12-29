-- pg_index_waste 0.1.0: Diagnose unused, validity, duplicates and measured bloat.
--
-- Stage 2 reports invalid indexes and indexes with no scans in the observed statistics window;
-- Stage 3 adds exact duplicate groups and the opt-in bloat measurement. It does not decide that an
-- index is waste: every no-scan row is a review candidate, and a constraint-owned index is never a
-- drop candidate. The functions never run DDL and never read table rows.

DO $floor$
BEGIN
  IF current_setting('server_version_num')::int < 140000 THEN
    RAISE EXCEPTION 'pg_index_waste needs PostgreSQL 14 or later; this is %', current_setting('server_version');
  END IF;
END
$floor$;

CREATE FUNCTION @extschema@.index_waste(
  p_window interval DEFAULT '30 days'
)
RETURNS TABLE (
  schema_name          name,
  table_name           name,
  index_name           name,
  index_oid            oid,
  table_oid            oid,
  kind                 text,
  certainty            text,
  drop_candidate       boolean,
  index_bytes          bigint,
  table_bytes          bigint,
  index_to_table_pct   numeric,
  idx_scan             bigint,
  idx_tup_read         bigint,
  idx_tup_fetch        bigint,
  stats_window_start   timestamptz,
  observed_window      interval,
  window_short         boolean,
  constraint_name      name,
  constraint_type      text,
  duplicate_group      text,
  duplicate_of         name,
  definition           text,
  reasons              text[],
  unknowns             text[],
  detail               text
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH settings AS (
  SELECT pg_postmaster_start_time() AS server_start,
         (SELECT d.stats_reset FROM pg_catalog.pg_stat_database d
           WHERE d.datname = pg_catalog.current_database()) AS stats_reset,
         current_setting('server_version_num')::int AS version_num,
         (pg_catalog.pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')
          OR current_setting('is_superuser') = 'on') AS has_stats
),
stats_window AS (
  SELECT s.*,
         greatest(coalesce(s.stats_reset, s.server_start), s.server_start) AS window_start,
         pg_catalog.now() - greatest(coalesce(s.stats_reset, s.server_start), s.server_start) AS observed,
         (pg_catalog.now() - greatest(coalesce(s.stats_reset, s.server_start), s.server_start))
           < coalesce(p_window, interval '30 days') AS short_window
    FROM settings s
),
indexes AS (
  SELECT n.nspname AS schema_name,
         t.relname AS table_name,
         ic.relname AS index_name,
         i.indexrelid AS index_oid,
         i.indrelid AS table_oid,
         i.indisvalid,
         i.indislive,
         i.indpred IS NOT NULL OR i.indexprs IS NOT NULL AS partial_or_expression,
         ic.relkind AS index_relkind,
         am.amname,
         i.indkey::text AS key_columns,
         i.indclass::text AS opclasses,
         i.indcollation::text AS collations,
         i.indoption::text AS sort_options,
         i.indnkeyatts, i.indnatts, i.indisunique,
         coalesce((pg_catalog.to_jsonb(i)->>'indnullsnotdistinct')::boolean, false) AS nulls_not_distinct,
         pg_catalog.pg_get_expr(i.indexprs, i.indrelid) AS expression_tree,
         pg_catalog.pg_get_expr(i.indpred, i.indrelid) AS predicate,
         s.idx_scan, s.idx_tup_read, s.idx_tup_fetch,
         c.oid AS constraint_oid, c.conname AS constraint_name, c.contype::text AS constraint_type,
         pg_catalog.pg_get_indexdef(i.indexrelid) AS definition,
         pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes,
         pg_catalog.pg_relation_size(i.indrelid) AS table_bytes,
         EXISTS (SELECT 1 FROM pg_catalog.pg_constraint f
                  WHERE f.contype = 'f' AND f.conrelid = i.indrelid) AS has_fk,
         EXISTS (SELECT 1 FROM pg_catalog.pg_stat_progress_create_index p
                  WHERE p.index_relid = i.indexrelid) AS build_active,
         COALESCE(ts.seq_scan, 0) + COALESCE(ts.idx_scan, 0) AS table_scans
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_catalog.pg_class t ON t.oid = i.indrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
    JOIN pg_catalog.pg_am am ON am.oid = ic.relam
    JOIN pg_catalog.pg_stat_user_indexes s ON s.indexrelid = i.indexrelid
    LEFT JOIN pg_catalog.pg_stat_user_tables ts ON ts.relid = i.indrelid
    LEFT JOIN pg_catalog.pg_constraint c ON c.conindid = i.indexrelid
   WHERE i.indislive
),
fingerprinted AS (
  SELECT x.*,
         md5(concat_ws('|',
           x.table_oid::text, x.amname, x.key_columns, x.opclasses, x.collations,
           x.sort_options, x.indnkeyatts::text, x.indnatts::text,
           x.indisunique::text, x.nulls_not_distinct::text,
           coalesce(x.expression_tree, ''), coalesce(x.predicate, '')
         )) AS fingerprint
    FROM indexes x
),
duplicate_groups AS (
  SELECT f.fingerprint,
         count(*)::bigint AS member_count,
         (array_agg(f.index_oid ORDER BY (f.constraint_oid IS NOT NULL) DESC,
                                      f.indisvalid DESC,
                                      COALESCE(f.idx_scan, 0) DESC,
                                      f.index_bytes DESC, f.index_oid))[1] AS keeper_oid,
         (array_agg(f.index_name ORDER BY (f.constraint_oid IS NOT NULL) DESC,
                                      f.indisvalid DESC,
                                      COALESCE(f.idx_scan, 0) DESC,
                                      f.index_bytes DESC, f.index_oid))[1] AS keeper_name
    FROM fingerprinted f
   WHERE f.indisvalid AND f.index_relkind <> 'I'
   GROUP BY f.fingerprint
  HAVING count(*) > 1
)
SELECT x.schema_name, x.table_name, x.index_name, x.index_oid, x.table_oid,
       CASE WHEN NOT x.indisvalid THEN 'invalid'
            WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid THEN 'exact duplicate'
            WHEN x.constraint_oid IS NOT NULL THEN 'enforces a rule'
            ELSE 'no scans recorded' END AS kind,
       CASE WHEN NOT x.indisvalid THEN
              CASE WHEN x.index_relkind = 'I' OR x.build_active OR NOT w.has_stats
                   THEN 'not established' ELSE 'certain' END
            WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid THEN 'certain'
            WHEN x.constraint_oid IS NOT NULL THEN 'derived'
            ELSE 'not established' END AS certainty,
       ((NOT x.indisvalid AND x.index_relkind <> 'I'
         AND NOT x.build_active AND w.has_stats AND x.constraint_oid IS NULL)
        OR (dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid
            AND x.constraint_oid IS NULL)) AS drop_candidate,
       x.index_bytes, x.table_bytes,
       CASE WHEN x.table_bytes > 0
            THEN round(100.0 * x.index_bytes / x.table_bytes, 2) END,
       COALESCE(x.idx_scan, 0), COALESCE(x.idx_tup_read, 0), COALESCE(x.idx_tup_fetch, 0),
       w.window_start, w.observed, w.short_window,
       x.constraint_name, x.constraint_type, dg.fingerprint,
       CASE WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid
            THEN dg.keeper_name END,
       x.definition,
       array_remove(ARRAY[
         CASE WHEN NOT x.indisvalid
              THEN 'indisvalid is false and indislive is true; the index cannot answer queries'::text END,
         CASE WHEN x.indisvalid AND COALESCE(x.idx_scan, 0) = 0
              THEN pg_catalog.format('no scans are recorded in the observed window starting %s; the index creation time is not known', w.window_start) END,
         CASE WHEN x.indisvalid AND COALESCE(x.idx_scan, 0) = 0
              THEN 'index use on a standby is not visible from the primary'::text END,
         CASE WHEN x.constraint_oid IS NOT NULL
              THEN 'the index enforces a constraint; dropping the index would drop the rule'::text END,
         CASE WHEN x.partial_or_expression
              THEN 'a partial or expression index is used only when its predicate or expression matches'::text END,
         CASE WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid
              THEN pg_catalog.format('an exact duplicate of %I exists; keep the preferred side', dg.keeper_name) END,
         CASE WHEN x.indisvalid AND COALESCE(x.idx_scan, 0) = 0
              THEN 'a rare or seasonal query may use it outside the observed window'::text END,
         CASE WHEN x.indisvalid AND COALESCE(x.idx_scan, 0) = 0 AND x.table_scans = 0
              THEN 'the table may be idle; zero index scans do not prove zero table use'::text END,
         CASE WHEN x.indisvalid AND COALESCE(x.idx_scan, 0) = 0 AND x.table_bytes < 8388608
              THEN 'the table is small; the planner may choose a sequential scan'::text END,
         CASE WHEN x.has_fk
              THEN 'a foreign-key cascade may use the index'::text END,
         CASE WHEN w.short_window
              THEN 'the statistics window is shorter than 30 days'::text END
       ], NULL) AS reasons,
       array_remove(ARRAY[
         'index creation time is not known; the statistics window is not the index lifetime'::text,
         CASE WHEN w.version_num < 160000
              THEN 'last_idx_scan is not available on PostgreSQL 14 and 15'::text END,
         CASE WHEN NOT x.indisvalid AND NOT w.has_stats
              THEN 'a build may still be in progress; pg_read_all_stats is needed to see pg_stat_progress_create_index'::text END,
         CASE WHEN x.build_active
              THEN 'an index build is in progress; do not treat the invalid index as a failed build'::text END,
         CASE WHEN x.index_relkind = 'I'
              THEN 'a partitioned index has different drop and rebuild rules; v0.1 reports it as not established'::text END
       ], NULL) AS unknowns,
       CASE WHEN NOT x.indisvalid
            THEN pg_catalog.format('index %I.%I is invalid (%s)', x.schema_name, x.index_name, w.version_num)
            WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid
            THEN pg_catalog.format('index %I.%I is an exact duplicate of %I', x.schema_name, x.index_name, dg.keeper_name)
            WHEN x.constraint_oid IS NOT NULL
            THEN pg_catalog.format('index %I.%I enforces constraint %I; no scans are recorded', x.schema_name, x.index_name, x.constraint_name)
            ELSE pg_catalog.format('index %I.%I has no scans recorded since %s; review, do not drop by default', x.schema_name, x.index_name, w.window_start) END
  FROM fingerprinted x
 CROSS JOIN stats_window w
 LEFT JOIN duplicate_groups dg ON dg.fingerprint = x.fingerprint
 WHERE NOT x.indisvalid
    OR COALESCE(x.idx_scan, 0) = 0
    OR (dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid)
 ORDER BY CASE WHEN NOT x.indisvalid THEN 0
               WHEN dg.fingerprint IS NOT NULL AND x.index_oid <> dg.keeper_oid THEN 1
               WHEN x.constraint_oid IS NOT NULL THEN 2
               ELSE 3 END,
          x.index_bytes DESC, x.schema_name, x.table_name, x.index_name;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste(interval) IS
  'Invalid and no-scan index findings in the observed statistics window. A no-scan row is a review '
  'candidate, never an unused verdict; a constraint-owned index is never a drop candidate. Read-only.';

CREATE FUNCTION @extschema@.index_waste_text(
  p_window interval DEFAULT '30 days'
)
RETURNS SETOF text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT pg_catalog.format('%s: %I.%I index %I; certainty %s; %s%s',
                         w.kind, w.schema_name, w.table_name, w.index_name, w.certainty,
                         COALESCE(array_to_string(w.reasons, ' '), ''),
                         CASE WHEN cardinality(w.unknowns) = 0 THEN ''
                              ELSE pg_catalog.format(' Unknown: %s', array_to_string(w.unknowns, ' ')) END)
  FROM @extschema@.index_waste(p_window) w
 ORDER BY CASE WHEN w.kind = 'invalid' THEN 0
               WHEN w.kind = 'exact duplicate' THEN 1
               WHEN w.kind = 'enforces a rule' THEN 2
               ELSE 3 END,
          w.index_bytes DESC, w.schema_name, w.table_name, w.index_name;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_text(interval) IS
  'One sentence per index_waste() row, including certainty, reasons and unknowns. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_text(interval) FROM PUBLIC;

-- Measured bloat is opt-in and one index at a time. pgstattuple is optional and is never installed
-- or created here; without it the row is not measured with the reason.
CREATE FUNCTION @extschema@.index_waste_bloat(p_index_oid oid)
RETURNS TABLE (
  index_oid          oid,
  schema_name        name,
  table_name         name,
  index_name         name,
  measured           boolean,
  certainty          text,
  index_bytes        bigint,
  leaf_fragmentation numeric,
  avg_leaf_density   numeric,
  empty_pages        bigint,
  deleted_pages      bigint,
  reason             text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  idx        record;
  v_frag     numeric;
  v_density  numeric;
  v_empty    bigint;
  v_deleted  bigint;
  v_size     bigint;
  v_pgstat_schema text;
BEGIN
  SELECT n.nspname AS schema_name, t.relname AS table_name,
         ic.relname AS index_name, pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes
    INTO idx
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_catalog.pg_class t ON t.oid = i.indrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
   WHERE i.indexrelid = p_index_oid;

  IF NOT FOUND THEN
    RETURN QUERY SELECT p_index_oid, NULL::name, NULL::name, NULL::name,
                        false, 'not established'::text, NULL::bigint,
                        NULL::numeric, NULL::numeric, NULL::bigint, NULL::bigint,
                        pg_catalog.format('index oid %s was not found', p_index_oid);
    RETURN;
  END IF;

  SELECT n.nspname INTO v_pgstat_schema
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE p.proname = 'pgstatindex'
     AND p.pronargs = 1
     AND pg_catalog.pg_get_function_identity_arguments(p.oid) LIKE '%regclass%'
   ORDER BY (n.nspname = 'public') DESC, n.nspname
   LIMIT 1;

  IF v_pgstat_schema IS NULL THEN
    RETURN QUERY SELECT p_index_oid, idx.schema_name, idx.table_name, idx.index_name,
                        false, 'not measured'::text, idx.index_bytes,
                        NULL::numeric, NULL::numeric, NULL::bigint, NULL::bigint,
                        'pgstattuple is not installed; install it separately and grant pg_stat_scan_tables for the measurement';
    RETURN;
  END IF;

  BEGIN
    EXECUTE pg_catalog.format(
        'SELECT leaf_fragmentation, avg_leaf_density, empty_pages, deleted_pages FROM %I.pgstatindex($1)',
        v_pgstat_schema)
      INTO v_frag, v_density, v_empty, v_deleted
      USING p_index_oid::regclass;
    RETURN QUERY SELECT p_index_oid, idx.schema_name, idx.table_name, idx.index_name,
                        true, 'measured'::text, idx.index_bytes,
                        v_frag, v_density, v_empty, v_deleted,
                        'raw pgstatindex numbers; no threshold and no verdict'::text;
  EXCEPTION WHEN OTHERS THEN
    RETURN QUERY SELECT p_index_oid, idx.schema_name, idx.table_name, idx.index_name,
                        false, 'not measured'::text, idx.index_bytes,
                        NULL::numeric, NULL::numeric, NULL::bigint, NULL::bigint,
                        SQLERRM;
  END;
END
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_bloat(oid) IS
  'One opt-in pgstatindex measurement for one index, with raw fragmentation and density and no '
  'verdict. Without pgstattuple it returns not measured with the reason. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_bloat(oid) FROM PUBLIC;

-- Act: one reviewed statement per candidate, returned and never executed. The default keeps a
-- no-scan finding review-only; p_include_unused is the explicit opt-in approved for v0.1.
-- A constraint-owned index gets no statement, and an uncertain invalid row gets no statement.
CREATE FUNCTION @extschema@.index_waste_command(
  p_window interval DEFAULT '30 days',
  p_include_unused boolean DEFAULT false
)
RETURNS TABLE (
  schema_name name,
  table_name name,
  index_name name,
  kind text,
  certainty text,
  command text,
  loses text
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH findings AS (
  SELECT w.*, c.relkind AS index_relkind
    FROM @extschema@.index_waste(p_window) w
    JOIN pg_catalog.pg_class c ON c.oid = w.index_oid
)
SELECT f.schema_name, f.table_name, f.index_name, f.kind, f.certainty,
       CASE
         WHEN f.constraint_name IS NOT NULL THEN NULL
         WHEN f.kind = 'invalid' AND f.certainty = 'certain'
              AND f.index_relkind <> 'I'
           THEN pg_catalog.format('REINDEX INDEX CONCURRENTLY %I.%I;', f.schema_name, f.index_name)
         WHEN f.kind = 'exact duplicate' AND f.drop_candidate
              AND f.index_relkind <> 'I'
           THEN pg_catalog.format('DROP INDEX CONCURRENTLY %I.%I;', f.schema_name, f.index_name)
         WHEN f.kind = 'no scans recorded' AND p_include_unused
              AND f.index_relkind <> 'I'
           THEN pg_catalog.format('DROP INDEX CONCURRENTLY %I.%I;', f.schema_name, f.index_name)
       END AS command,
       CASE
         WHEN f.constraint_name IS NOT NULL THEN
           pg_catalog.format('index %I.%I is owned by constraint %I; no DROP INDEX is offered. v0.1 does not print ALTER TABLE ... DROP CONSTRAINT.', f.schema_name, f.index_name, f.constraint_name)
         WHEN f.kind = 'invalid' AND f.certainty <> 'certain' THEN
           'invalid index is not established: a build may be active, the index may be partitioned, or pg_read_all_stats may be missing; no statement is offered'
         WHEN f.kind = 'invalid' AND f.index_relkind = 'I' THEN
           'partitioned index: not established; no statement is offered'
         WHEN f.kind = 'invalid' THEN
           pg_catalog.format('reindex the invalid index; a failed build may instead be dropped by hand. Lock level and extra disk are not established in v0.1; extra disk up to about %s bytes. Primary statistics only: standby use is not visible.', f.index_bytes)
         WHEN f.kind = 'exact duplicate' THEN
           pg_catalog.format('exact duplicate of %I; keep the preferred side. DROP INDEX CONCURRENTLY frees about %s bytes and cannot run in a transaction block. Lock level is not established in v0.1. Primary statistics only: standby use is not visible.', f.duplicate_of, f.index_bytes)
         WHEN f.kind = 'no scans recorded' AND f.index_relkind = 'I' THEN
           'partitioned index: not established; no statement is offered'
         WHEN f.kind = 'no scans recorded' AND NOT p_include_unused THEN
           'review-only in v0.1: no scans in the observed window is not proof of waste; pass p_include_unused => true to print a DROP INDEX CONCURRENTLY candidate'
         WHEN f.kind = 'no scans recorded' THEN
           pg_catalog.format('explicit opt-in: no scans in the observed window; primary statistics only, standby use is not visible, and the index creation time is not known. DROP INDEX CONCURRENTLY frees about %s bytes and cannot run in a transaction block. Lock level is not established in v0.1.', f.index_bytes)
         ELSE 'no statement: this finding is not an actionable drop or reindex candidate'
       END AS loses
  FROM findings f
 WHERE f.kind IN ('invalid', 'exact duplicate', 'no scans recorded', 'enforces a rule')
 ORDER BY CASE f.kind WHEN 'invalid' THEN 0
                     WHEN 'exact duplicate' THEN 1
                     WHEN 'enforces a rule' THEN 2
                     ELSE 3 END,
          f.index_bytes DESC, f.schema_name, f.table_name, f.index_name;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_command(interval, boolean) IS
  'One reviewed statement per candidate, returned and never run. Invalid indexes get REINDEX INDEX '
  'CONCURRENTLY; duplicate non-keepers get DROP INDEX CONCURRENTLY; no-scan indexes are review-only '
  'unless p_include_unused is true. Constraint-owned and uncertain rows get no statement; each row '
  'carries the refusal or the lock, space and standby caveat. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_command(interval, boolean) FROM PUBLIC;

-- The opt-in bloat overload names one index, uses the measured pgstatindex row only, and returns
-- no statement when the measurement is absent or failed.
CREATE FUNCTION @extschema@.index_waste_command(p_index_oid oid)
RETURNS TABLE (
  schema_name name,
  table_name name,
  index_name name,
  kind text,
  certainty text,
  command text,
  loses text
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH b AS (
  SELECT * FROM @extschema@.index_waste_bloat(p_index_oid)
)
SELECT b.schema_name, b.table_name, b.index_name,
       CASE WHEN b.measured THEN 'bloat measured' ELSE 'bloat not measured' END,
       b.certainty,
       CASE WHEN b.measured
            THEN pg_catalog.format('REINDEX INDEX CONCURRENTLY %I.%I;', b.schema_name, b.index_name) END,
       CASE WHEN b.measured
            THEN pg_catalog.format('measured leaf_fragmentation %s, avg_leaf_density %s; extra disk up to about %s bytes; lock level not established in v0.1; this is a measurement, not a verdict', b.leaf_fragmentation, b.avg_leaf_density, b.index_bytes)
            ELSE b.reason END
  FROM b;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_command(oid) IS
  'One reviewed REINDEX INDEX CONCURRENTLY statement for one index only when index_waste_bloat '
  'measured it. A missing pgstattuple or a failed measurement returns no statement and the reason. '
  'Read-only: it returns the statement and never runs it.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_command(oid) FROM PUBLIC;
