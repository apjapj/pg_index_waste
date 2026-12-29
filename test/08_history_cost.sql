-- 08_history_cost.sql: the history readers stay cheap on a long history (audit IW-1).
--
-- 200 indexes x 3000 samples (600,000 history rows), counters still for the whole history, which is
-- the case that made the 0.2.0 draft read every equal-valued sample per index. The test times
-- index_waste_scans_still() against that draft's lookup, written out below, on the same data in
-- the same transaction, so a slow or busy host slows both. It requires the shipped reader to be at
-- least five times faster and to return the same answer. Runs in a transaction and rolls back.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(3);

DELETE FROM public.index_waste_alert;
DELETE FROM public.index_waste_snapshot;
INSERT INTO public.index_waste_snapshot (sampled_at, window_start, indexes, findings)
SELECT '2030-01-01'::timestamptz + s * interval '1 hour', '2029-12-01', 200, 0
  FROM generate_series(1, 3000) s;
INSERT INTO public.index_waste_history
  (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, idx_scan, idx_tup_read, index_bytes)
SELECT '2030-01-01'::timestamptz + s * interval '1 hour', 1000000 + i, 1, 'x', 't', 'i' || i, true, 100 + i, 0, 8192
  FROM generate_series(1, 3000) s, generate_series(1, 200) i;
ANALYZE public.index_waste_history;
ANALYZE public.index_waste_snapshot;

CREATE TEMP TABLE cost (what text, ms numeric, answer text);

DO $$
DECLARE
  t0 timestamptz;
  v  text;
BEGIN
  -- Warm both paths once, then time each.
  PERFORM count(*) FROM public.index_waste_scans_still();
  t0 := clock_timestamp();
  SELECT md5(string_agg(index_oid || ':' || still_since, ',' ORDER BY index_oid)) INTO v
    FROM public.index_waste_scans_still();
  INSERT INTO cost VALUES ('shipped', extract(epoch FROM clock_timestamp() - t0) * 1000, v);

  t0 := clock_timestamp();
  WITH latest AS (
    SELECT s.sampled_at, s.window_start FROM public.index_waste_snapshot s
     ORDER BY s.sampled_at DESC LIMIT 1
  ), cur AS (
    SELECT h.*, l.window_start FROM public.index_waste_history h
      JOIN latest l ON l.sampled_at = h.sampled_at
  )
  SELECT md5(string_agg(c.index_oid || ':' ||
           (SELECT min(p.sampled_at)
              FROM public.index_waste_history p
              JOIN public.index_waste_snapshot ps ON ps.sampled_at = p.sampled_at
             WHERE p.index_oid = c.index_oid
               AND ps.window_start IS NOT DISTINCT FROM c.window_start
               AND p.idx_scan = c.idx_scan), ',' ORDER BY c.index_oid)) INTO v
    FROM cur c;
  INSERT INTO cost VALUES ('draft', extract(epoch FROM clock_timestamp() - t0) * 1000, v);
END $$;

SELECT is(
    (SELECT answer FROM cost WHERE what = 'shipped'),
    (SELECT answer FROM cost WHERE what = 'draft'),
    'the reader finds the same still-since times as the draft lookup'
);
SELECT ok(
    (SELECT s.ms * 5 < d.ms FROM cost s, cost d WHERE s.what = 'shipped' AND d.what = 'draft'),
    'the reader is at least five times faster than the draft lookup on a 600,000-row history'
);
SELECT ok(
    (SELECT ms < 2000 FROM cost WHERE what = 'shipped'),
    'the reader answers in under two seconds on a 600,000-row history'
);
SELECT diag(string_agg(what || ' ' || round(ms) || ' ms', ', ' ORDER BY what)) FROM cost;

SELECT * FROM finish();
ROLLBACK;
