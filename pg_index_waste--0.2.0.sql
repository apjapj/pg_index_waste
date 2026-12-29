-- pg_index_waste 0.2.0: Diagnose unused, validity, duplicates and measured bloat; Detect and Review.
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
    LEFT JOIN pg_catalog.pg_constraint c ON c.conindid = i.indexrelid AND c.contype IN ('p', 'u', 'x')
   WHERE i.indislive
     -- The extension's own history tables and their indexes are not findings (audit IW-3).
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                       JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
                      WHERE d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass
                        AND d.objid = i.indrelid AND d.deptype = 'e'
                        AND e.extname = 'pg_index_waste')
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

-- 0.2.0: Detect and Review. One sample header and one history row per user index per sample; one
-- standing alert per (alert, index). The sampler is the only writer of the history, and the alerts
-- read the latest sample, never the live catalogue, so an alert is about a change between two
-- samples. Nothing here runs DDL on a user table, reads table rows, or stores query text.

CREATE TABLE @extschema@.index_waste_snapshot (
  sampled_at   timestamptz PRIMARY KEY,
  window_start timestamptz,
  indexes      int NOT NULL,
  findings     int NOT NULL,
  gaps         text[] NOT NULL DEFAULT '{}'
);

COMMENT ON TABLE @extschema@.index_waste_snapshot IS
  'One row per index_waste_sample() call. window_start is the statistics window start at that sample; '
  'a change of window_start means the scan counters restarted. gaps names a class the sample could '
  'not read; an alert for that class is neither sent nor cleared from that sample.';

CREATE TABLE @extschema@.index_waste_history (
  sampled_at      timestamptz NOT NULL
                  REFERENCES @extschema@.index_waste_snapshot(sampled_at) ON DELETE CASCADE,
  index_oid       oid NOT NULL,
  table_oid       oid NOT NULL,
  schema_name     name NOT NULL,
  table_name      name NOT NULL,
  index_name      name NOT NULL,
  valid           boolean NOT NULL,
  kind            text,
  certainty       text,
  idx_scan        bigint NOT NULL,
  idx_tup_read    bigint NOT NULL,
  index_bytes     bigint NOT NULL,
  constraint_name name,
  duplicate_of    name,
  PRIMARY KEY (sampled_at, index_oid)
);

COMMENT ON TABLE @extschema@.index_waste_history IS
  'Every user index at each sample: identity, validity, scans, size, constraint and the index_waste() '
  'kind when it has one (NULL when the index is not a finding). It stores no definition, no query '
  'text and no personal data.';

-- The history readers look up one index's samples by counter value (scans_still) and by any
-- earlier scan (had_scans); without this the per-index lookups scan the whole history.
CREATE INDEX index_waste_history_index_scan ON @extschema@.index_waste_history (index_oid, idx_scan, sampled_at);

REVOKE ALL ON TABLE @extschema@.index_waste_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.index_waste_history FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('@extschema@.index_waste_snapshot', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.index_waste_history', '');

CREATE FUNCTION @extschema@.index_waste_sample(
  p_sampled_at timestamptz DEFAULT NULL
)
RETURNS TABLE (
  sampled_at timestamptz,
  indexes    int,
  findings   int,
  gaps       text[]
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_at       timestamptz;
  v_window   timestamptz;
  v_gaps     text[] := '{}';
  v_indexes  int;
  v_findings int;
BEGIN
  v_at := coalesce(p_sampled_at, pg_catalog.now());

  IF EXISTS (SELECT 1 FROM @extschema@.index_waste_snapshot s WHERE s.sampled_at = v_at) THEN
    RAISE EXCEPTION 'index_waste_sample: a sample already exists at %', v_at
      USING ERRCODE = 'unique_violation';
  END IF;

  SELECT greatest(coalesce(d.stats_reset, pg_catalog.pg_postmaster_start_time()),
                  pg_catalog.pg_postmaster_start_time())
    INTO v_window
    FROM pg_catalog.pg_stat_database d
   WHERE d.datname = pg_catalog.current_database();

  IF NOT (pg_catalog.pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')
          OR current_setting('is_superuser') = 'on') THEN
    v_gaps := v_gaps || 'invalid: pg_read_all_stats is missing, so an index build in progress cannot be told from a failed one'::text;
  END IF;

  INSERT INTO @extschema@.index_waste_snapshot (sampled_at, window_start, indexes, findings, gaps)
  VALUES (v_at, v_window, 0, 0, v_gaps);

  INSERT INTO @extschema@.index_waste_history
    (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, kind, certainty,
     idx_scan, idx_tup_read, index_bytes, constraint_name, duplicate_of)
  SELECT v_at, s.indexrelid, s.relid, s.schemaname, s.relname, s.indexrelname, i.indisvalid,
         w.kind, w.certainty,
         coalesce(s.idx_scan, 0), coalesce(s.idx_tup_read, 0),
         pg_catalog.pg_relation_size(s.indexrelid),
         c.conname, w.duplicate_of
    FROM pg_catalog.pg_stat_user_indexes s
    JOIN pg_catalog.pg_index i ON i.indexrelid = s.indexrelid
    LEFT JOIN pg_catalog.pg_constraint c ON c.conindid = s.indexrelid AND c.contype IN ('p', 'u', 'x')
    LEFT JOIN @extschema@.index_waste() w ON w.index_oid = s.indexrelid
   WHERE i.indislive
     -- The extension's own history tables and their indexes are not findings (audit IW-3).
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                       JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
                      WHERE d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass
                        AND d.objid = s.relid AND d.deptype = 'e'
                        AND e.extname = 'pg_index_waste')
   ORDER BY s.indexrelid;
  GET DIAGNOSTICS v_indexes = ROW_COUNT;

  SELECT count(*)::int INTO v_findings
    FROM @extschema@.index_waste_history h
   WHERE h.sampled_at = v_at AND h.kind IS NOT NULL;

  UPDATE @extschema@.index_waste_snapshot s
     SET indexes = v_indexes, findings = v_findings
   WHERE s.sampled_at = v_at;

  RETURN QUERY SELECT v_at, v_indexes, v_findings, v_gaps;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_sample(timestamptz) IS
  'Record one sample: every user index with its scans, size, validity and index_waste() kind, plus '
  'the statistics window start and any class the sample could not read. The only writer of the history.';

CREATE FUNCTION @extschema@.index_waste_prune(
  p_older_than interval DEFAULT '90 days'
)
RETURNS TABLE (
  snapshots    bigint,
  history_rows bigint
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_cutoff  timestamptz;
  v_history bigint;
  v_samples bigint;
BEGIN
  IF p_older_than IS NULL OR p_older_than < interval '0' THEN
    RAISE EXCEPTION 'index_waste_prune: the interval must not be negative or null'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_cutoff := pg_catalog.now() - p_older_than;
  DELETE FROM @extschema@.index_waste_history h WHERE h.sampled_at < v_cutoff;
  GET DIAGNOSTICS v_history = ROW_COUNT;
  DELETE FROM @extschema@.index_waste_snapshot s WHERE s.sampled_at < v_cutoff;
  GET DIAGNOSTICS v_samples = ROW_COUNT;
  RETURN QUERY SELECT v_samples, v_history;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_prune(interval) IS
  'Delete samples and their history older than the interval and return the rows removed. The default '
  'keeps 90 days, three times the default scan window; keep more than the window you alert on. '
  'Nothing schedules it.';

-- Review: how each index moved between the first and the latest sample in the history, and since
-- when its scan counter has been still. Evidence, not a score.
CREATE FUNCTION @extschema@.index_waste_scans_still(
  p_window interval DEFAULT '30 days'
)
RETURNS TABLE (
  index_oid    oid,
  schema_name  name,
  table_name   name,
  index_name   name,
  sampled_at   timestamptz,
  idx_scan     bigint,
  index_bytes  bigint,
  had_scans    boolean,
  still_since  timestamptz,
  still_for    interval,
  window_full  boolean,
  window_start timestamptz
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH latest AS (
  SELECT s.sampled_at, s.window_start
    FROM @extschema@.index_waste_snapshot s
   ORDER BY s.sampled_at DESC
   LIMIT 1
),
cur AS (
  SELECT h.*, l.window_start
    FROM @extschema@.index_waste_history h
    JOIN latest l ON l.sampled_at = h.sampled_at
   WHERE h.valid
),
calc AS (
  SELECT c.*,
         -- Both lookups are single probes of index_waste_history_index_scan, (index_oid, idx_scan,
         -- sampled_at): one per index in the latest sample, whatever the length of the history.
         (c.idx_scan > 0 OR EXISTS (
            SELECT 1 FROM @extschema@.index_waste_history p
             WHERE p.index_oid = c.index_oid AND p.idx_scan > 0)) AS had_scans,
         -- Within one statistics window the counter only rises, so a counter still at zero proves
         -- no scans since the window start, and a counter equal to an earlier sample's proves no
         -- scans since that sample. Samples from an earlier window are never used: a reset loses
         -- the scans between the last sample and the reset. A sample belongs to the current window
         -- when it was taken at or after the window start, because the window starts at the reset
         -- or the server start, and every earlier window ended before it.
         CASE WHEN c.idx_scan = 0 THEN c.window_start
              ELSE (SELECT min(p.sampled_at)
                      FROM @extschema@.index_waste_history p
                     WHERE p.index_oid = c.index_oid
                       AND p.idx_scan = c.idx_scan
                       AND p.sampled_at >= c.window_start)
         END AS still_since
    FROM cur c
)
SELECT c.index_oid, c.schema_name, c.table_name, c.index_name, c.sampled_at, c.idx_scan,
       c.index_bytes, c.had_scans, c.still_since, c.sampled_at - c.still_since,
       c.still_since IS NOT NULL
         AND c.sampled_at - c.still_since >= coalesce(p_window, interval '30 days'),
       c.window_start
  FROM calc c
 ORDER BY c.sampled_at - c.still_since DESC NULLS LAST, c.schema_name, c.table_name, c.index_name;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_scans_still(interval) IS
  'For each valid index in the latest sample: whether it ever had scans in the history, and since when '
  'its scan counter has not moved, proved within one statistics window only. window_full is true when '
  'that span covers the whole window. Read-only.';

-- Detect. One standing alert per (alert, index). Binary, like pg_config_risk: level is 1 and
-- previous_level is null at onset; there is no escalation. The subject is fixed at onset from the
-- schema-qualified index name and kept until the clear, so a rename cannot split one incident.
CREATE TABLE @extschema@.index_waste_alert (
  alert         text NOT NULL CHECK (alert IN ('invalid', 'exact duplicate', 'scans stopped')),
  index_oid     oid NOT NULL,
  subject       text NOT NULL,
  level         int NOT NULL,
  first_seen    timestamptz NOT NULL,
  last_notified timestamptz NOT NULL,
  schema_name   name NOT NULL,
  table_name    name NOT NULL,
  index_name    name NOT NULL,
  window_start  timestamptz,
  idx_scan      bigint NOT NULL,
  PRIMARY KEY (alert, index_oid)
);

COMMENT ON TABLE @extschema@.index_waste_alert IS
  'Index alerts currently standing. It stores the incident state, not a history, and no query text. '
  'window_start and idx_scan are the counter at onset, so a scans-stopped alert clears only on a '
  'scan seen after it.';

REVOKE ALL ON TABLE @extschema@.index_waste_alert FROM PUBLIC;

CREATE FUNCTION @extschema@.index_waste_notify(
  p_window interval DEFAULT '30 days'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  r          record;
  v_latest   timestamptz;
  v_gaps     text[];
  v_window   timestamptz;
  v_inserted int;
  v_count    bigint := 0;
  v_subject  text;
BEGIN
  SELECT s.sampled_at, s.gaps, s.window_start INTO v_latest, v_gaps, v_window
    FROM @extschema@.index_waste_snapshot s
   ORDER BY s.sampled_at DESC
   LIMIT 1;
  IF v_latest IS NULL THEN
    RETURN 0;
  END IF;

  FOR r IN
    SELECT 'invalid'::text AS alert, h.index_oid, h.schema_name, h.table_name, h.index_name,
           h.index_bytes, h.idx_scan, NULL::name AS duplicate_of, NULL::timestamptz AS still_since
      FROM @extschema@.index_waste_history h
     WHERE h.sampled_at = v_latest AND h.kind = 'invalid' AND h.certainty = 'certain'
    UNION ALL
    SELECT 'exact duplicate', h.index_oid, h.schema_name, h.table_name, h.index_name,
           h.index_bytes, h.idx_scan, h.duplicate_of, NULL
      FROM @extschema@.index_waste_history h
     WHERE h.sampled_at = v_latest AND h.kind = 'exact duplicate'
    UNION ALL
    SELECT 'scans stopped', q.index_oid, q.schema_name, q.table_name, q.index_name,
           q.index_bytes, q.idx_scan, NULL, q.still_since
      FROM @extschema@.index_waste_scans_still(p_window) q
     WHERE q.had_scans AND q.window_full
    ORDER BY 1, 3, 5
  LOOP
    v_subject := pg_catalog.format('%s index %I.%I',
                                   CASE r.alert WHEN 'invalid' THEN 'invalid'
                                                WHEN 'exact duplicate' THEN 'duplicate'
                                                ELSE 'idle' END,
                                   r.schema_name, r.index_name);
    INSERT INTO @extschema@.index_waste_alert
      (alert, index_oid, subject, level, first_seen, last_notified, schema_name, table_name,
       index_name, window_start, idx_scan)
    VALUES (r.alert, r.index_oid, v_subject, 1, pg_catalog.now(), pg_catalog.now(), r.schema_name,
            r.table_name, r.index_name, v_window, r.idx_scan)
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    IF v_inserted = 0 THEN
      CONTINUE;
    END IF;

    PERFORM pg_catalog.pg_notify('index_waste', pg_catalog.json_build_object(
      'tool',           'pg_index_waste',
      'channel',        'index_waste',
      'event',          'alerting',
      'subject',        v_subject,
      'sampled_at',     pg_catalog.now(),
      'level',          1,
      'previous_level', NULL,
      'alert',          r.alert,
      'schema_name',    r.schema_name,
      'table_name',     r.table_name,
      'index_name',     r.index_name,
      'index_bytes',    r.index_bytes,
      'idx_scan',       r.idx_scan,
      'duplicate_of',   r.duplicate_of,
      'still_since',    r.still_since,
      'sample_time',    v_latest
    )::text);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_notify(interval) IS
  'Send alerting once per new invalid index, new exact duplicate, or index whose scans stopped for a '
  'whole window, read from the latest sample, on the index_waste channel. No escalation; no query text.';

CREATE FUNCTION @extschema@.index_waste_notify_resolved()
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  a        record;
  v_latest timestamptz;
  v_gaps   text[];
  v_window timestamptz;
  v_now    record;
  v_gone   boolean;
  v_clear  boolean;
  v_reason text;
  v_count  bigint := 0;
BEGIN
  SELECT s.sampled_at, s.gaps, s.window_start INTO v_latest, v_gaps, v_window
    FROM @extschema@.index_waste_snapshot s
   ORDER BY s.sampled_at DESC
   LIMIT 1;
  IF v_latest IS NULL THEN
    RETURN 0;
  END IF;

  FOR a IN SELECT * FROM @extschema@.index_waste_alert ORDER BY alert, subject LOOP
    SELECT h.* INTO v_now
      FROM @extschema@.index_waste_history h
     WHERE h.sampled_at = v_latest AND h.index_oid = a.index_oid;
    v_gone := NOT FOUND;
    v_clear := false;

    IF v_gone THEN
      v_clear := true;
      v_reason := 'the index is gone';
    ELSIF a.alert = 'invalid' THEN
      -- Validity is read from pg_index, so it needs no privilege; a still-invalid index never clears.
      IF v_now.valid THEN
        v_clear := true;
        v_reason := 'the index is valid again';
      END IF;
    ELSIF a.alert = 'exact duplicate' THEN
      IF v_now.kind IS DISTINCT FROM 'exact duplicate' THEN
        v_clear := true;
        v_reason := 'the index is no longer an exact duplicate';
      END IF;
    ELSIF a.alert = 'scans stopped' THEN
      -- Only a scan seen after the onset clears. A statistics reset sets the counter to zero and
      -- proves nothing either way, so it neither clears nor re-alerts.
      IF (v_window IS NOT DISTINCT FROM a.window_start AND v_now.idx_scan > a.idx_scan)
         OR (v_window IS DISTINCT FROM a.window_start AND v_now.idx_scan > 0) THEN
        v_clear := true;
        v_reason := 'a scan was recorded after the alert';
      END IF;
    END IF;

    IF NOT v_clear THEN
      CONTINUE;
    END IF;

    DELETE FROM @extschema@.index_waste_alert x
     WHERE x.alert = a.alert AND x.index_oid = a.index_oid;
    PERFORM pg_catalog.pg_notify('index_waste', pg_catalog.json_build_object(
      'tool',           'pg_index_waste',
      'channel',        'index_waste',
      'event',          'cleared',
      'subject',        a.subject,
      'sampled_at',     pg_catalog.now(),
      'level',          a.level,
      'alert',          a.alert,
      'schema_name',    a.schema_name,
      'table_name',     a.table_name,
      'index_name',     a.index_name,
      'reason',         v_reason,
      'sample_time',    v_latest
    )::text);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_notify_resolved() IS
  'Send cleared once for each standing alert the latest sample shows is gone: the index was dropped, '
  'became valid, stopped being a duplicate, or recorded a scan. A sample gap or a statistics reset '
  'does not clear.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_sample(timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_prune(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_scans_still(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_notify(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_notify_resolved() FROM PUBLIC;

-- Weekly check: foreign keys with no index on the referencing columns. Deleting or changing a key in
-- the referenced table makes PostgreSQL look up matching rows in the referencing table; without an
-- index that is a sequential scan per key. It is a catalogue read, cheap to run, but the answer moves
-- only when the schema does, so it belongs in a weekly check rather than the sampler or the alerts.
-- It returns a CREATE INDEX CONCURRENTLY statement and never runs it.
CREATE FUNCTION @extschema@.index_waste_fk_missing()
RETURNS TABLE (
  schema_name      name,
  table_name       name,
  constraint_name  name,
  fk_columns       name[],
  referenced_table text,
  on_delete        text,
  on_update        text,
  table_bytes      bigint,
  referenced_bytes bigint,
  certainty        text,
  command          text,
  reasons          text[]
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH fk AS (
  SELECT c.oid AS con_oid, c.conname, c.conrelid, c.confrelid, c.conkey,
         c.confdeltype, c.confupdtype,
         n.nspname AS schema_name, t.relname AS table_name, t.relkind,
         pg_catalog.format('%I.%I', rn.nspname, r.relname) AS referenced_table,
         (SELECT array_agg(a.attname ORDER BY k.ord)
            FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum) AS fk_columns,
         (SELECT array_agg(k ORDER BY k) FROM unnest(c.conkey) k) AS sorted_key
    FROM pg_catalog.pg_constraint c
    JOIN pg_catalog.pg_class t ON t.oid = c.conrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
    JOIN pg_catalog.pg_class r ON r.oid = c.confrelid
    JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE c.contype = 'f'
     AND c.conparentid = 0
     AND n.nspname NOT IN ('pg_catalog', 'information_schema')
     AND n.nspname !~ '^pg_toast'
     -- The extension's own history tables and their indexes are not findings (audit IW-3).
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                       JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
                      WHERE d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass
                        AND d.objid = c.conrelid AND d.deptype = 'e'
                        AND e.extname = 'pg_index_waste')
),
-- An index covers the key when it is valid, not partial, a B-tree (or a one-column hash for a
-- one-column key), and its leading key columns are exactly the foreign-key columns, in any order.
-- A partitioned table is covered by a partitioned index on the parent, or when every leaf
-- partition has its own covering index; columns are matched by name, because a partition's
-- attribute numbers can differ from its parent's.
targets AS (
  SELECT f.con_oid, f.conrelid AS relid, true AS is_self FROM fk f
  UNION ALL
  SELECT f.con_oid, pt.relid, false
    FROM fk f
    CROSS JOIN LATERAL pg_catalog.pg_partition_tree(f.conrelid) pt
   WHERE f.relkind = 'p' AND pt.isleaf
),
tkeys AS (
  SELECT t.con_oid, t.relid, t.is_self, cardinality(f.fk_columns) AS k,
         (SELECT array_agg(a.attnum ORDER BY a.attnum)
            FROM pg_catalog.pg_attribute a
           WHERE a.attrelid = t.relid AND a.attname = ANY (f.fk_columns) AND NOT a.attisdropped) AS sorted_key
    FROM targets t
    JOIN fk f ON f.con_oid = t.con_oid
),
idx AS (
  SELECT tk.con_oid, tk.relid, tk.is_self, i.indexrelid,
         (i.indisvalid OR ic.relkind = 'I') AND i.indpred IS NULL
           AND (am.amname = 'btree' OR (am.amname = 'hash' AND tk.k = 1))
           AS usable,
         i.indisvalid, i.indpred IS NOT NULL AS partial, am.amname
    FROM tkeys tk
    JOIN pg_catalog.pg_index i ON i.indrelid = tk.relid
    JOIN pg_catalog.pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_catalog.pg_am am ON am.oid = ic.relam
   WHERE cardinality(tk.sorted_key) = tk.k
     AND i.indnkeyatts >= tk.k
     AND (SELECT array_agg(i.indkey[g] ORDER BY i.indkey[g])
            FROM generate_series(0, tk.k - 1) g) = tk.sorted_key
),
cov AS (
  SELECT f.con_oid,
         EXISTS (SELECT 1 FROM idx x WHERE x.con_oid = f.con_oid AND x.is_self AND x.usable) AS self_covered,
         (SELECT count(*) FROM tkeys t WHERE t.con_oid = f.con_oid AND NOT t.is_self) AS leaves,
         (SELECT count(*) FROM tkeys t WHERE t.con_oid = f.con_oid AND NOT t.is_self
             AND EXISTS (SELECT 1 FROM idx x WHERE x.con_oid = t.con_oid AND x.relid = t.relid AND x.usable)) AS leaves_covered,
         (SELECT string_agg(pg_catalog.format('%I.%I', rn.nspname, r.relname), ', ' ORDER BY rn.nspname, r.relname)
            FROM (SELECT t.relid FROM tkeys t
                   WHERE t.con_oid = f.con_oid AND NOT t.is_self
                     AND NOT EXISTS (SELECT 1 FROM idx x WHERE x.con_oid = t.con_oid AND x.relid = t.relid AND x.usable)
                   ORDER BY t.relid LIMIT 3) u
            JOIN pg_catalog.pg_class r ON r.oid = u.relid
            JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace) AS uncovered_sample
    FROM fk f
)
SELECT f.schema_name, f.table_name, f.conname, f.fk_columns, f.referenced_table,
       CASE f.confdeltype WHEN 'a' THEN 'no action' WHEN 'r' THEN 'restrict' WHEN 'c' THEN 'cascade'
                          WHEN 'n' THEN 'set null' WHEN 'd' THEN 'set default' END,
       CASE f.confupdtype WHEN 'a' THEN 'no action' WHEN 'r' THEN 'restrict' WHEN 'c' THEN 'cascade'
                          WHEN 'n' THEN 'set null' WHEN 'd' THEN 'set default' END,
       pg_catalog.pg_total_relation_size(f.conrelid),
       pg_catalog.pg_total_relation_size(f.confrelid),
       'certain'::text,
       CASE WHEN f.relkind = 'p' THEN NULL
            ELSE pg_catalog.format('CREATE INDEX CONCURRENTLY ON %I.%I (%s);', f.schema_name, f.table_name,
                   (SELECT string_agg(pg_catalog.quote_ident(c), ', ' ORDER BY o)
                      FROM unnest(f.fk_columns) WITH ORDINALITY AS u(c, o))) END,
       array_remove(ARRAY[
         pg_catalog.format('deleting or changing a key in %s looks up matching rows in %I.%I; with no index on %s that is a sequential scan for each key',
                           f.referenced_table, f.schema_name, f.table_name, array_to_string(f.fk_columns, ', ')),
         CASE WHEN f.confdeltype = 'c'
              THEN 'ON DELETE CASCADE also deletes the matching rows, so each parent delete scans this table'::text END,
         'if the referenced keys are never deleted or changed, the index buys nothing and still costs every write here'::text,
         CASE WHEN pg_catalog.pg_total_relation_size(f.conrelid) < 8388608
              THEN 'the table is small; a sequential scan is cheap today'::text END,
         CASE WHEN EXISTS (SELECT 1 FROM idx x WHERE x.con_oid = f.con_oid AND x.is_self AND NOT x.usable)
              THEN (SELECT pg_catalog.format('an index on these columns exists but does not count: %s',
                             string_agg(CASE WHEN x.partial THEN 'partial'
                                             WHEN NOT x.indisvalid THEN 'invalid'
                                             ELSE x.amname END, ', '))
                      FROM idx x WHERE x.con_oid = f.con_oid AND x.is_self AND NOT x.usable) END,
         CASE WHEN f.relkind = 'p' AND cv.leaves = 0
              THEN 'the table is partitioned and has no partitions yet; there is no index on the parent'::text
              WHEN f.relkind = 'p'
              THEN pg_catalog.format('the table is partitioned: %s of %s partitions have no usable index (%s%s) and the parent has no partitioned index; CREATE INDEX CONCURRENTLY cannot run on the parent, so no statement is offered: build the index on each partition, then on the parent',
                                     cv.leaves - cv.leaves_covered, cv.leaves, cv.uncovered_sample,
                                     CASE WHEN cv.leaves - cv.leaves_covered > 3 THEN ', ...' ELSE '' END) END,
         CASE WHEN f.relkind <> 'p'
              THEN 'CREATE INDEX CONCURRENTLY cannot run in a transaction block, needs extra disk for the new index, and leaves an invalid index if it fails'::text END
       ], NULL)
  FROM fk f
  JOIN cov cv ON cv.con_oid = f.con_oid
 WHERE NOT cv.self_covered
   AND (f.relkind <> 'p' OR cv.leaves = 0 OR cv.leaves_covered < cv.leaves)
 ORDER BY pg_catalog.pg_total_relation_size(f.conrelid) DESC, f.schema_name, f.table_name, f.conname;
$fn$;

COMMENT ON FUNCTION @extschema@.index_waste_fk_missing() IS
  'Weekly check: foreign keys whose referencing columns have no usable index, with the reasons it may '
  'not matter and one CREATE INDEX CONCURRENTLY statement, returned and never run. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.index_waste_fk_missing() FROM PUBLIC;
