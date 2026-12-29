-- 06_detect_review.sql: the 0.2.0 sampler, history and alerts.
--
-- The invalid and duplicate alerts use real indexes: a failed concurrent unique build and an exact
-- duplicate, sampled live, with the actual NOTIFY captured by a listening dblink session. The
-- scans-stopped rule needs weeks of history and counters that move, which a test cannot wait for, so
-- those cases write sample rows directly with fixed times and counters. Everything it creates is
-- dropped at the end; the extension tables are emptied before and after.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

SELECT plan(33);

DELETE FROM public.index_waste_alert;
DELETE FROM public.index_waste_snapshot;
DROP SCHEMA IF EXISTS iw_detect CASCADE;

DO $$
BEGIN
  BEGIN PERFORM dblink_disconnect('iw_listen'); EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN PERFORM dblink_disconnect('iw_build'); EXCEPTION WHEN OTHERS THEN NULL; END;
END $$;

CREATE SCHEMA iw_detect;
CREATE TABLE iw_detect.dup (id integer, v text);
CREATE INDEX dup_a ON iw_detect.dup (id);
CREATE INDEX dup_b ON iw_detect.dup (id);
CREATE TABLE iw_detect.bad (id integer);
INSERT INTO iw_detect.bad VALUES (1), (1);

SELECT dblink_connect('iw_build', 'dbname=' || current_database());
DO $$
BEGIN
  PERFORM dblink_exec('iw_build', 'CREATE UNIQUE INDEX CONCURRENTLY bad_idx ON iw_detect.bad (id)');
EXCEPTION WHEN OTHERS THEN
  NULL;
END $$;
SELECT dblink_disconnect('iw_build');

SELECT dblink_connect('iw_listen', 'dbname=' || current_database());
SELECT dblink_exec('iw_listen', 'LISTEN index_waste');

CREATE TEMP TABLE iw_payloads (notify_name text, be_pid integer, extra text);
CREATE FUNCTION pg_temp.collect(p_event text, p_subject text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  FOR i IN 1..100 LOOP
    INSERT INTO iw_payloads SELECT * FROM dblink_get_notify('iw_listen');
    EXIT WHEN EXISTS (SELECT 1 FROM iw_payloads
                       WHERE extra::jsonb ->> 'event' = p_event
                         AND extra::jsonb ->> 'subject' = p_subject);
    PERFORM pg_sleep(0.05);
  END LOOP;
END $$;

-- 1. A live sample records every user index, the window start and no gap for a superuser.
CREATE TEMP TABLE s1 AS SELECT * FROM public.index_waste_sample('2030-01-01 00:00+00');

SELECT ok(
    (SELECT indexes >= 3 AND findings >= 2 FROM s1),
    'the sample records the indexes and counts the findings'
);
SELECT is(
    (SELECT gaps FROM public.index_waste_snapshot WHERE sampled_at = '2030-01-01 00:00+00'),
    '{}'::text[],
    'a superuser sample records no gap'
);
SELECT is(
    (SELECT window_start FROM public.index_waste_snapshot WHERE sampled_at = '2030-01-01 00:00+00'),
    (SELECT greatest(coalesce(stats_reset, pg_postmaster_start_time()), pg_postmaster_start_time())
       FROM pg_stat_database WHERE datname = current_database()),
    'the sample stores the statistics window start'
);
SELECT is(
    (SELECT kind FROM public.index_waste_history
      WHERE sampled_at = '2030-01-01 00:00+00' AND index_name = 'bad_idx'),
    'invalid',
    'the failed build is recorded as invalid'
);
SELECT is(
    (SELECT count(*)::int FROM public.index_waste_history
      WHERE sampled_at = '2030-01-01 00:00+00' AND schema_name = 'iw_detect'
        AND kind = 'exact duplicate'),
    1,
    'one side of the duplicate pair is recorded as the duplicate'
);
SELECT throws_ok(
    $$SELECT * FROM public.index_waste_sample('2030-01-01 00:00+00')$$,
    '23505',
    NULL,
    'a second sample at the same instant is refused'
);

-- 1a. The extension's own tables and indexes are not findings and are not sampled (audit IW-3):
-- its history index has no scans on a fresh install and would otherwise be listed.
SELECT is(
    (SELECT count(*)::int FROM index_waste() WHERE table_name::text LIKE 'index\_waste\_%'),
    0,
    'index_waste() leaves out the extension''s own tables and indexes'
);
SELECT is(
    (SELECT count(*)::int FROM public.index_waste_history
      WHERE sampled_at = '2030-01-01 00:00+00' AND table_name::text LIKE 'index\_waste\_%'),
    0,
    'the sampler does not record the extension''s own indexes'
);

-- 1b. 0.1.0 returned a referenced primary key twice: once for its own constraint and once for the
-- foreign key, whose pg_constraint row names the referenced index too. One row, its own constraint.
CREATE TABLE iw_detect.parent (id integer PRIMARY KEY);
CREATE TABLE iw_detect.child (parent_id integer REFERENCES iw_detect.parent);
SELECT is(
    (SELECT array_agg(constraint_name::text) FROM index_waste() WHERE index_name = 'parent_pkey'),
    ARRAY['parent_pkey'],
    'a primary key that a foreign key references is one row, owned by its own constraint'
);
DROP TABLE iw_detect.child, iw_detect.parent;

-- 2. A re-run of the same fixture records the same rows.
SELECT * FROM public.index_waste_sample('2030-01-01 00:01+00');
SELECT is(
    (SELECT string_agg(concat_ws('|', index_name, valid, kind, certainty, idx_scan, index_bytes,
                                 constraint_name, duplicate_of), E'\n' ORDER BY index_name)
       FROM public.index_waste_history
      WHERE sampled_at = '2030-01-01 00:01+00' AND schema_name = 'iw_detect'),
    (SELECT string_agg(concat_ws('|', index_name, valid, kind, certainty, idx_scan, index_bytes,
                                 constraint_name, duplicate_of), E'\n' ORDER BY index_name)
       FROM public.index_waste_history
      WHERE sampled_at = '2030-01-01 00:00+00' AND schema_name = 'iw_detect'),
    'a sample re-run on the same fixture is identical'
);

-- 3. Onset: one alerting per new invalid index and new exact duplicate, sent once.
CREATE TEMP TABLE n1 AS SELECT public.index_waste_notify() AS sent;
SELECT ok((SELECT sent >= 2 FROM n1), 'the first call sends the invalid and duplicate onsets');
SELECT is(
    (SELECT array_agg(alert ORDER BY alert) FROM public.index_waste_alert WHERE schema_name = 'iw_detect'),
    ARRAY['exact duplicate', 'invalid'],
    'the invalid index and the duplicate are standing alerts'
);
SELECT is(public.index_waste_notify(), 0::bigint, 'a second call on the same sample sends nothing');

SELECT pg_temp.collect('alerting', 'invalid index iw_detect.bad_idx');
SELECT is(
    (SELECT count(*)::int FROM iw_payloads
      WHERE extra::jsonb ->> 'subject' = 'invalid index iw_detect.bad_idx'),
    1,
    'exactly one invalid onset reached the listener'
);
SELECT ok(
    (SELECT bool_and(extra::jsonb ?& ARRAY['tool', 'channel', 'event', 'subject', 'sampled_at',
                                            'level', 'previous_level'])
       FROM iw_payloads),
    'every payload carries the family keys'
);
SELECT is(
    (SELECT extra::jsonb - 'sampled_at' - 'index_bytes' - 'sample_time' FROM iw_payloads
      WHERE extra::jsonb ->> 'subject' = 'invalid index iw_detect.bad_idx'),
    '{"tool": "pg_index_waste", "channel": "index_waste", "event": "alerting", "subject": "invalid index iw_detect.bad_idx", "level": 1, "previous_level": null, "alert": "invalid", "schema_name": "iw_detect", "table_name": "bad", "index_name": "bad_idx", "idx_scan": 0, "duplicate_of": null, "still_since": null}'::jsonb,
    'the invalid onset payload has the shipped shape'
);
SELECT ok(
    (SELECT bool_and(octet_length(extra) < 7999 AND extra !~* 'select|create index') FROM iw_payloads),
    'payloads stay under the NOTIFY ceiling and carry no statement text'
);

-- 4. Clear: the duplicate is dropped and the invalid index rebuilt; each clears once.
DROP INDEX iw_detect.dup_b;
DELETE FROM iw_detect.bad;
REINDEX INDEX iw_detect.bad_idx;
SELECT * FROM public.index_waste_sample('2030-01-02 00:00+00');
SELECT is(public.index_waste_notify_resolved(), 2::bigint, 'the dropped duplicate and the rebuilt index clear');
SELECT is(public.index_waste_notify_resolved(), 0::bigint, 'a clear is sent once');
SELECT pg_temp.collect('cleared', 'invalid index iw_detect.bad_idx');
SELECT is(
    (SELECT extra::jsonb ->> 'reason' FROM iw_payloads
      WHERE extra::jsonb ->> 'event' = 'cleared'
        AND extra::jsonb ->> 'subject' = 'invalid index iw_detect.bad_idx'),
    'the index is valid again',
    'the cleared payload names why'
);
SELECT ok(
    (SELECT extra::jsonb ->> 'level' = '1' AND NOT extra::jsonb ? 'previous_level' FROM iw_payloads
      WHERE extra::jsonb ->> 'event' = 'cleared'
        AND extra::jsonb ->> 'subject' = 'invalid index iw_detect.bad_idx'),
    'the cleared payload carries the last level and omits previous_level'
);

-- 5. A gap: a role without pg_read_all_stats cannot tell a build in progress from a failed one. Its
-- sample records the gap, the invalid row is not established, and no invalid onset is sent.
DELETE FROM public.index_waste_alert;
DELETE FROM public.index_waste_snapshot;
CREATE TABLE iw_detect.bad2 (id integer);
INSERT INTO iw_detect.bad2 VALUES (2), (2);
SELECT dblink_connect('iw_build', 'dbname=' || current_database());
DO $$
BEGIN
  PERFORM dblink_exec('iw_build', 'CREATE UNIQUE INDEX CONCURRENTLY bad2_idx ON iw_detect.bad2 (id)');
EXCEPTION WHEN OTHERS THEN
  NULL;
END $$;
SELECT dblink_disconnect('iw_build');
DROP ROLE IF EXISTS iw_sampler;
CREATE ROLE iw_sampler;
GRANT USAGE ON SCHEMA iw_detect TO iw_sampler;
GRANT EXECUTE ON FUNCTION public.index_waste(interval), public.index_waste_sample(timestamptz) TO iw_sampler;
GRANT SELECT, INSERT, UPDATE ON public.index_waste_snapshot, public.index_waste_history TO iw_sampler;
SET ROLE iw_sampler;
SELECT * FROM public.index_waste_sample('2030-01-03 00:00+00');
RESET ROLE;
SELECT ok(
    (SELECT gaps[1] LIKE 'invalid:%' FROM public.index_waste_snapshot WHERE sampled_at = '2030-01-03 00:00+00'),
    'a sample without pg_read_all_stats records the invalid gap'
);
SELECT is(public.index_waste_notify(), 0::bigint, 'a sample with an invalid gap sends no invalid onset');
REVOKE ALL ON public.index_waste_snapshot, public.index_waste_history FROM iw_sampler;
REVOKE ALL ON FUNCTION public.index_waste(interval), public.index_waste_sample(timestamptz) FROM iw_sampler;
REVOKE USAGE ON SCHEMA iw_detect FROM iw_sampler;
DROP ROLE iw_sampler;
DROP TABLE iw_detect.bad2;

-- 6. Scans stopped, from written history. One statistics window starting 2029-11-01.
DELETE FROM public.index_waste_snapshot;
INSERT INTO public.index_waste_snapshot (sampled_at, window_start, indexes, findings) VALUES
  ('2029-12-01 00:00+00', '2029-11-01 00:00+00', 4, 0),
  ('2029-12-10 00:00+00', '2029-11-01 00:00+00', 4, 0),
  ('2030-01-15 00:00+00', '2029-11-01 00:00+00', 4, 0);
-- quiet_idx: 5, then 7, then 7: still since 2029-12-10, 36 days, over a 30-day window.
-- busy_idx: 5, 7, 9: scanned in the last interval.
-- never_idx: 0 throughout: no scans ever seen, so it is the no-scans class, not this alert.
-- recent_idx: 3, 3, 3 but only since 2030-01-01: first seen 14 days ago.
INSERT INTO public.index_waste_history
  (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, kind, certainty,
   idx_scan, idx_tup_read, index_bytes)
VALUES
  ('2029-12-01 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, NULL, NULL, 5, 5, 8192),
  ('2029-12-10 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, NULL, NULL, 7, 7, 8192),
  ('2030-01-15 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, NULL, NULL, 7, 7, 8192),
  ('2029-12-01 00:00+00', 910002, 910000, 'iw_detect', 't', 'busy_idx', true, NULL, NULL, 5, 5, 8192),
  ('2029-12-10 00:00+00', 910002, 910000, 'iw_detect', 't', 'busy_idx', true, NULL, NULL, 7, 7, 8192),
  ('2030-01-15 00:00+00', 910002, 910000, 'iw_detect', 't', 'busy_idx', true, NULL, NULL, 9, 9, 8192),
  ('2029-12-01 00:00+00', 910003, 910000, 'iw_detect', 't', 'never_idx', true, 'no scans recorded', 'not established', 0, 0, 8192),
  ('2029-12-10 00:00+00', 910003, 910000, 'iw_detect', 't', 'never_idx', true, 'no scans recorded', 'not established', 0, 0, 8192),
  ('2030-01-15 00:00+00', 910003, 910000, 'iw_detect', 't', 'never_idx', true, 'no scans recorded', 'not established', 0, 0, 8192),
  ('2030-01-15 00:00+00', 910004, 910000, 'iw_detect', 't', 'recent_idx', true, NULL, NULL, 3, 3, 8192);

SELECT is(
    (SELECT still_since FROM public.index_waste_scans_still() WHERE index_name = 'quiet_idx'),
    '2029-12-10 00:00+00'::timestamptz,
    'the counter is still since the first sample that shows its current value'
);
SELECT is(
    (SELECT array_agg(index_name::text ORDER BY index_name) FROM public.index_waste_scans_still()
      WHERE had_scans AND window_full),
    ARRAY['quiet_idx'],
    'only the index that had scans and then none for a full window qualifies'
);
SELECT is(
    (SELECT window_full FROM public.index_waste_scans_still('60 days') WHERE index_name = 'quiet_idx'),
    false,
    'a longer window is not yet covered'
);
SELECT is(public.index_waste_notify(), 1::bigint, 'one scans-stopped onset is sent');
SELECT is(
    (SELECT subject FROM public.index_waste_alert WHERE alert = 'scans stopped'),
    'idle index iw_detect.quiet_idx',
    'the scans-stopped subject names the index'
);

-- 7. A statistics reset sets the counter to zero. That proves nothing, so it does not clear, and
-- the new window is too short to re-alert.
INSERT INTO public.index_waste_snapshot (sampled_at, window_start, indexes, findings) VALUES
  ('2030-01-20 00:00+00', '2030-01-18 00:00+00', 4, 0);
INSERT INTO public.index_waste_history
  (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, kind, certainty,
   idx_scan, idx_tup_read, index_bytes)
VALUES
  ('2030-01-20 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, NULL, NULL, 0, 0, 8192),
  ('2030-01-20 00:00+00', 910002, 910000, 'iw_detect', 't', 'busy_idx', true, NULL, NULL, 0, 0, 8192);
SELECT is(public.index_waste_notify_resolved(), 0::bigint, 'a statistics reset does not clear the alert');
SELECT is(
    (SELECT window_full FROM public.index_waste_scans_still() WHERE index_name = 'busy_idx'),
    false,
    'after a reset, earlier samples are not used to call an index still'
);

-- 8. A scan after the onset clears it, once.
INSERT INTO public.index_waste_snapshot (sampled_at, window_start, indexes, findings) VALUES
  ('2030-01-21 00:00+00', '2030-01-18 00:00+00', 4, 0);
INSERT INTO public.index_waste_history
  (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, kind, certainty,
   idx_scan, idx_tup_read, index_bytes)
VALUES
  ('2030-01-21 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, NULL, NULL, 1, 1, 8192);
SELECT is(public.index_waste_notify_resolved(), 1::bigint, 'a scan after the onset clears it');
SELECT is((SELECT count(*)::int FROM public.index_waste_alert), 0, 'no alert is left standing');

-- 9. Prune removes old samples and their history together.
INSERT INTO public.index_waste_snapshot (sampled_at, window_start, indexes, findings) VALUES
  ('2020-01-01 00:00+00', '2019-12-01 00:00+00', 1, 0);
INSERT INTO public.index_waste_history
  (sampled_at, index_oid, table_oid, schema_name, table_name, index_name, valid, idx_scan, idx_tup_read, index_bytes)
VALUES ('2020-01-01 00:00+00', 910001, 910000, 'iw_detect', 't', 'quiet_idx', true, 1, 1, 8192);
SELECT is(
    (SELECT (snapshots, history_rows)::text FROM public.index_waste_prune('1 day')),
    '(1,1)',
    'prune removes the old sample and its history, and keeps the rest'
);

SELECT dblink_disconnect('iw_listen');
DELETE FROM public.index_waste_alert;
DELETE FROM public.index_waste_snapshot;
DROP SCHEMA iw_detect CASCADE;

SELECT * FROM finish();
