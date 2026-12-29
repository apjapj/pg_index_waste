-- 05_stage_install.sql: stage-specific install, grants and negative contract assertions moved out of
-- 00_install.sql when the shared template took over the extension-level invariants. The test runs
-- in a transaction and rolls back.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(17);

DROP ROLE IF EXISTS index_waste_reader;
DROP ROLE IF EXISTS index_waste_no_grant;
CREATE ROLE index_waste_reader;
CREATE ROLE index_waste_no_grant;

SELECT is(
    (SELECT extversion FROM pg_extension WHERE extname = 'pg_index_waste'),
    '0.2.0',
    'the extension reports version 0.2.0'
);

SELECT ok(
    to_regprocedure('public.index_waste(interval)') IS NOT NULL
    AND to_regprocedure('public.index_waste_text(interval)') IS NOT NULL
    AND to_regprocedure('public.index_waste_bloat(oid)') IS NOT NULL,
    'the Stage 2 and Stage 3 readers exist'
);

SELECT ok(
    to_regprocedure('public.index_waste_command(interval, boolean)') IS NOT NULL
    AND to_regprocedure('public.index_waste_command(oid)') IS NOT NULL,
    'the Stage 4 Act command and its bloat overload exist'
);

SELECT ok(
    to_regprocedure('public.index_waste_sample(timestamptz)') IS NOT NULL
    AND to_regprocedure('public.index_waste_prune(interval)') IS NOT NULL
    AND to_regprocedure('public.index_waste_scans_still(interval)') IS NOT NULL
    AND to_regprocedure('public.index_waste_notify(interval)') IS NOT NULL
    AND to_regprocedure('public.index_waste_notify_resolved()') IS NOT NULL
    AND to_regprocedure('public.index_waste_fk_missing()') IS NOT NULL,
    'the 0.2.0 sampler, review, alert and foreign-key functions exist'
);

SELECT is(
    (SELECT array_agg(c.relname::text ORDER BY c.relname)
       FROM pg_class c
       JOIN pg_depend d ON d.objid = c.oid AND d.classid = 'pg_class'::regclass
                       AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_index_waste' AND c.relkind = 'r'),
    ARRAY['index_waste_alert', 'index_waste_history', 'index_waste_snapshot'],
    'the extension owns exactly the snapshot, history and alert tables'
);

SELECT is(
    (SELECT array_agg(p.proname::text ORDER BY p.proname)
       FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_index_waste'
        AND p.prosrc ~* 'pg_notify'),
    ARRAY['index_waste_notify', 'index_waste_notify_resolved'],
    'only the two alert functions send a NOTIFY'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1 FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
         WHERE e.extname = 'pg_index_waste'
           AND p.proname IN ('index_waste_sample', 'index_waste_prune', 'index_waste_scans_still',
                             'index_waste_notify', 'index_waste_notify_resolved',
                             'index_waste_fk_missing')
           AND (has_function_privilege('index_waste_no_grant', p.oid, 'EXECUTE')
                OR has_function_privilege('index_waste_reader', p.oid, 'EXECUTE'))
    ),
    'the 0.2.0 functions are granted to nobody by the extension'
);

GRANT EXECUTE ON FUNCTION
    public.index_waste(interval),
    public.index_waste_text(interval),
    public.index_waste_bloat(oid),
    public.index_waste_command(interval, boolean),
    public.index_waste_command(oid)
TO index_waste_reader;

SET LOCAL ROLE index_waste_reader;
SELECT ok((SELECT count(*) >= 0 FROM index_waste()), 'the reader role can execute index_waste()');
SELECT ok((SELECT count(*) >= 0 FROM index_waste_text()), 'the reader role can execute index_waste_text()');
SELECT ok((SELECT count(*) >= 0 FROM index_waste_bloat(0::oid)), 'the reader role can execute index_waste_bloat()');
SELECT ok((SELECT count(*) >= 0 FROM index_waste_command()), 'the reader role can execute index_waste_command()');
SELECT ok((SELECT count(*) >= 0 FROM index_waste_command(0::oid)), 'the reader role can execute the bloat command overload');
RESET ROLE;

SELECT ok(NOT has_function_privilege('index_waste_no_grant', 'public.index_waste(interval)', 'EXECUTE'),
          'a role with no grant cannot execute index_waste()');
SELECT ok(NOT has_function_privilege('index_waste_no_grant', 'public.index_waste_text(interval)', 'EXECUTE'),
          'a role with no grant cannot execute index_waste_text()');
SELECT ok(NOT has_function_privilege('index_waste_no_grant', 'public.index_waste_bloat(oid)', 'EXECUTE'),
          'a role with no grant cannot execute index_waste_bloat()');
SELECT ok(NOT has_function_privilege('index_waste_no_grant', 'public.index_waste_command(interval, boolean)', 'EXECUTE'),
          'a role with no grant cannot execute index_waste_command()');
SELECT ok(NOT has_function_privilege('index_waste_no_grant', 'public.index_waste_command(oid)', 'EXECUTE'),
          'a role with no grant cannot execute the bloat command overload');

SELECT * FROM finish();
ROLLBACK;
