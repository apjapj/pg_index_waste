-- 03_pgstattuple.sql: the bloat reader must find pgstattuple in public and in another schema.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

CREATE EXTENSION IF NOT EXISTS pgstattuple;
CREATE TABLE iw_pgst_t (id integer, v text);
INSERT INTO iw_pgst_t VALUES (1, repeat('x', 100)), (2, repeat('y', 100));
CREATE INDEX iw_pgst_i ON iw_pgst_t (v);

SELECT ok(
    (SELECT measured FROM index_waste_bloat('iw_pgst_i'::regclass)),
    'the bloat reader measures with pgstattuple in public'
);
SELECT is(
    (SELECT certainty FROM index_waste_bloat('iw_pgst_i'::regclass)),
    'measured',
    'the public measurement has measured certainty'
);

CREATE SCHEMA iw_pgst_schema;
ALTER EXTENSION pgstattuple SET SCHEMA iw_pgst_schema;

SELECT ok(
    (SELECT measured FROM index_waste_bloat('iw_pgst_i'::regclass)),
    'the bloat reader measures with pgstattuple in another schema'
);
SELECT ok(
    (SELECT leaf_fragmentation IS NOT NULL
       FROM index_waste_bloat('iw_pgst_i'::regclass)),
    'the custom-schema measurement returns raw pgstatindex numbers'
);

SELECT ok(
    (SELECT command LIKE 'REINDEX INDEX CONCURRENTLY%'
       FROM index_waste_command('iw_pgst_i'::regclass::oid)),
    'the measured bloat overload returns one reindex statement'
);

SELECT * FROM finish();
ROLLBACK;
