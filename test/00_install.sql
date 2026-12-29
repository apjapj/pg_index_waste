-- vendored from the extension template at 04b1687b1dc6; do not edit here.
-- Edit the template and re-run its sync.sh for this repository.
-- template-sha256: 6b8bbdd31646c8bf548e4f3147c7ada633cf917a7df2939dd148d3b706ec2b5d
-- 00_install.sql: the extension installs, reports a version, and keeps its objects out of PUBLIC's
-- hands. Extension-level invariants only; the stage-specific object list belongs in 01_*.sql.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

SELECT has_extension('pg_index_waste');

SELECT matches(
    (SELECT extversion FROM pg_extension WHERE extname = 'pg_index_waste'),
    '^[0-9]+\.[0-9]+\.[0-9]+$',
    'the extension reports a version'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid
                          AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
          CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) AS acl
         WHERE e.extname = 'pg_index_waste'
           AND acl.grantee = 0
           AND acl.privilege_type = 'EXECUTE'
    ),
    'no extension function is executable by PUBLIC'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_class c
          JOIN pg_depend d ON d.objid = c.oid
                          AND d.classid = 'pg_class'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
          CROSS JOIN LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) AS acl
         WHERE e.extname = 'pg_index_waste'
           AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
           AND acl.grantee = 0
           AND acl.privilege_type IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE')
    ),
    'no extension table is readable or writable by PUBLIC'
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
           AND p.prosecdef
    ),
    'no extension function is SECURITY DEFINER'
);

SELECT * FROM finish();
ROLLBACK;
