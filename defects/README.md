# defects: re-injecting the bugs the tests already caught

Each pair here is one defect: `<id>.patch` reverses the fix against
`pg_index_waste--0.1.0.sql`, and `<id>.meta` names the test that must fail while the patch is applied.
`scripts/check-defects.sh` runs the named test on the pristine tree (the control, which must pass) and
on the patched tree (which must fail), then reports how many recorded defects are still caught.

```
make defects PG=14
make defects PG=18
```

A defect the suite no longer catches is a regression: the command exits non-zero. A defect that
cannot run is reported and never counted as caught.

| id | found | test |
|---|---|---|
| `no-scan-drop-candidate` | Stage 2 Diagnose review, 2026-11-07 | `test/01_index_waste.sql` |
| `constraint-not-protected` | Stage 2 Diagnose review, 2026-11-07 | `test/01_index_waste.sql` |
| `predicate-ignored` | Stage 3 duplicate review, 2026-11-07 | `test/02_duplicates_bloat.sql` |
| `opclass-ignored` | Stage 3 duplicate review, 2026-11-07 | `test/02_duplicates_bloat.sql` |
| `invalid-as-no-scan` | Stage 2 Diagnose review, 2026-11-07 | `test/01_index_waste.sql` |
