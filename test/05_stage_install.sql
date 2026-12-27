-- 05_stage_install.sql: stage-specific install, grants and negative contract assertions moved out of
-- 00_install.sql when the shared template took over the extension-level invariants. The test runs
-- in a transaction and rolls back.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(15);

DROP ROLE IF EXISTS index_waste_reader;
DROP ROLE IF EXISTS index_waste_no_grant;
CREATE ROLE index_waste_reader;
CREATE ROLE index_waste_no_grant;

SELECT is(
    (SELECT extversion FROM pg_extension WHERE extname = 'pg_index_waste'),
    '0.1.0',
    'the extension reports version 0.1.0'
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
    NOT EXISTS (
        SELECT 1
          FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = 'public'
           AND c.relname IN (
               'index_waste_snapshot',
               'index_waste_history',
               'index_waste_alert'
           )
    ),
    'the extension has no history or alert table'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid
                          AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
         WHERE e.extname = 'pg_index_waste'
           AND (p.prosrc ~* '(^|[^a-z_])notify([^a-z_]|$)' OR p.prosrc ~* 'pg_notify')
    ),
    'no extension function sends a NOTIFY'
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
