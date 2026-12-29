# pg_index_waste: design note

Status: approved on 2026-11-04, including all twelve decisions below; Stages 1 to 4 shipped in 0.1.0, and Stage 5, Detect and Review, is implemented in 0.2.0 as described under "Detect and Review" and in [alerting.md](alerting.md).

This is Stage 0 for the family row "Which indexes cost more than they give?". It follows the shape
of `pg-config-risk-design.md`: a small, certain tool, claims separated from evidence, and no action
run by the tool. Every statement about cost, lock level or planner behaviour is a hypothesis until
a test on each supported major proves it.

## The question

**Which indexes cost more than they give?**

A write on a table maintains every index on it. An index that is never read can still consume disk,
cache, WAL, vacuum work and write throughput. The tool ranks those costs against the evidence that
the index is actually used, and names the reasons the evidence may be incomplete.

It is not a tuning adviser and it does not decide that an index should be dropped. It reports what
it can measure, what it cannot see, and the exact statement a person may choose to run.

## Detect, Diagnose, Act, Review

| Step | What it does |
| :-- | :-- |
| Diagnose | `index_waste()` returns one row per candidate with: schema, table, index, index size, table size, scans and tuples read since the stats window, the window start, one primary `kind` (invalid, exact duplicate, enforces a rule, or no scans recorded), certainty, drop-candidate flag, constraint and duplicate identity, definition, reasons and unknowns. It does not return a `waste_classes` array, a separate `constraint_owned` boolean or a `validity` object; those were the earlier design shape, not the shipped Stage 3 row. |
| Act | `index_waste_command(p_window interval DEFAULT '30 days', p_include_unused boolean DEFAULT false)` returns one reviewed statement per candidate: `DROP INDEX CONCURRENTLY` or `REINDEX INDEX CONCURRENTLY`, schema-qualified and quoted. It never runs it. The statement column is NULL when no statement is offered; `loses` says why and names the lock, space and standby caveats. For a constraint index it prints no bare `DROP INDEX`; it says the constraint owns the index and names the constraint. `index_waste_command(oid)` is the opt-in measured-bloat overload |
| Detect | an alert on the family contract when a new invalid, duplicate or unused index appears between two samples, with a cleared event when it disappears. The sample records the index set, sizes and the waste classes |
| Review | sampled history shows when a candidate first appeared, how its scans and size moved, and whether an earlier recommendation was acted on or disappeared. It is evidence, not a score |

## The four waste classes

The claim "waste" needs a class, a measurement and at least one reason it may be wrong.

| Class | Evidence | Reasons the claim may be wrong |
| :-- | :-- | :-- |
| **Unused** | `pg_stat_user_indexes.idx_scan = 0` over the observed stats window; `idx_tup_read` and `idx_tup_fetch` are reported as supporting evidence, not a separate gate | The window may be shorter than the index's life or the workload cycle. The index may be used only on a standby. It may back a primary-key, unique or exclusion constraint. It may be needed for a foreign-key cascade or a rare critical query. It may be a partial or expression index whose predicate was not exercised. The table itself may have been idle |
| **Duplicate** | Two valid indexes on the same table with the same key columns, opclasses, collations, sort options, expressions, included columns and predicate | The comparison may ignore a predicate or expression difference. One may back a constraint. One may be on a partition and one on the parent. Prefix and overlapping indexes are not exact duplicates and are not called duplicates here |
| **Invalid** | `pg_index.indisvalid = false`, or `indisready = false` / `indislive = false` | A failed `CREATE INDEX CONCURRENTLY` may be intentionally left for inspection. An invalid index cannot be used by the planner, so it is not a normal unused candidate; it needs a drop or a reindex, and the tool must say which |
| **Bloated (measured)** | `pgstatindex()` leaf fragmentation and average leaf density, with the returned `pgstatindex` row and the extension version | The `pgstattuple` extension may be absent or not readable. The index may be small enough that the measurement is noisy. Fragmentation is not the same as reclaimable bytes under every workload. A bloated index may still be the best plan for a critical query |

An index with `idx_scan = 0` is not automatically printed as "unused". The row says "no scans in the
observed window" and then lists the reasons above that apply to that index. The word "unused" is a
classification, not a proof.

## What the diagnose output must contain

For every candidate, at least:

- `schema`, `table`, `index`, `index_oid`, `table_oid`.
- `index_bytes`, `table_bytes`, `index_to_table_pct`.
- `idx_scan`, `idx_tup_read`, `idx_tup_fetch`.
- `stats_window_start`: the later of server start and the database's
  `pg_stat_database.stats_reset`; there is no sampled-at fallback in v0.1. PostgreSQL does not expose
  an index creation time, so the tool says it cannot know whether the index existed for the whole
  window.
- `kind`: one primary value per row: `invalid`, `exact duplicate`, `enforces a rule` or `no scans
  recorded`. There is **no** `waste_classes` array in v0.1.
- `constraint_name` and `constraint_type` when `pg_constraint.conindid` names this index; there is
  **no** separate `constraint_owned` boolean.
- `definition`: `pg_get_indexdef()`.
- `reasons` and `unknowns`: the reasons the claim may be wrong and the named unmeasured facts. There
  is **no** `not_measured` array per class; the opt-in bloat function has its own `measured`,
  `certainty` and `reason` columns.
- The invalid row uses `indisvalid = false` and `indislive = true`; v0.1 does not return a separate
  `validity` object with `indisvalid`, `indisready` and `indislive`. A partitioned invalid index is
  `not established`.

## What the Act output must contain

`index_waste_command()` prints only statements; it never executes them. Its shipped shape is:

```text
schema_name, table_name, index_name, kind, certainty, command, loses
```

`command` is NULL when no statement is offered. `loses` carries the refusal, or the lock level,
space cost and standby caveat. Invalid indexes get `REINDEX INDEX CONCURRENTLY`; the row notes that a
failed build may instead be dropped by hand. Exact duplicate non-keepers get `DROP INDEX
CONCURRENTLY`. A no-scan index is review-only by default and gets a statement only with
`p_include_unused => true`. Constraint-owned, partitioned and uncertain rows get no statement.
`index_waste_command(oid)` measures one index with `pgstatindex` and returns `REINDEX INDEX
CONCURRENTLY` only when `measured` is true; a missing or failed measurement returns no statement and
the reason.

- For an invalid index: `REINDEX INDEX CONCURRENTLY <index>` in v0.1; the row says a failed build
  may instead be dropped by hand. The tool does not infer which choice the operator wants.
- For an exact duplicate: keep one index, prefer the constraint-owned or valid one with the most
  scans, and print `DROP INDEX CONCURRENTLY` for the others.
- For a measured bloat candidate: `index_waste_command(oid)` returns `REINDEX INDEX CONCURRENTLY
  <index>`, with the measured fragmentation and the approximate extra disk needed. Without a
  measurement it returns no statement.
- For an unused index: no statement by default. With the explicit `p_include_unused => true`, print
  `DROP INDEX CONCURRENTLY <index>` only when it is not constraint-owned and not partitioned. If
  it is constraint-owned, print no drop; say which constraint owns it and that v0.1 does not print
  `ALTER TABLE ... DROP CONSTRAINT`.
- Every identifier is schema-qualified and quoted with `quote_ident`. No statement is assembled
  from an unquoted name.
- The command row names the lock and the space cost it expects. Those claims are tested per major
  or printed as "not established".

`REINDEX CONCURRENTLY` and `DROP INDEX CONCURRENTLY` have restrictions: they cannot run inside a
transaction block, and a constraint-owned index cannot be dropped by `DROP INDEX` alone. The tool
prints the restriction instead of pretending the statement is universal.

## Detect and Review

A sample is one row per user index: identity, size, scans, tuples, validity, duplicate group,
constraint ownership, and the measured bloat numbers when available. The history table keeps the
samples so a reader can see whether a candidate is new or old and whether scans changed.

The alert is on the family contract: a new invalid index, a new exact duplicate, or an index that
crosses from some scans to no scans over a full observed window. The cleared event names the index
that disappeared or was reindexed. A sample that could not read a class records the gap; it does not
send a clear.

**As implemented in 0.2.0.** `index_waste_sample()` writes one `index_waste_snapshot` header (sample
time, statistics window start, counts, gaps) and one `index_waste_history` row per user index. The
measured bloat numbers are not sampled: `pgstatindex` reads the whole index, which is too heavy for a
schedule, so it stays the opt-in `index_waste_bloat(oid)`. Both alert functions read the latest
sample. "Some scans to no scans over a full window" is decided inside one statistics window: a zero
counter proves no scans since the window start, and a counter equal to an earlier sample's proves no
scans since that sample; the index must also have had a scan somewhere in the history. The only gap
a sample records today is the invalid class without `pg_read_all_stats`; such a sample's invalid rows
are `not established` and send no onset. A statistics reset is not a clear. The scans-stopped alert
clears only on a scan seen after the onset.

## Scenarios that must show the surprises

1. **The index was created after the statistics were reset.** `idx_scan = 0` is true but says nothing
   about the index's life. The output must say the window is shorter than the index and must not call
   it proven unused.
2. **The index is used only on a standby.** The primary shows zero scans. The tool must say it cannot
   see a standby unless it is connected there; it must not recommend a drop on primary evidence alone.
3. **The index is a primary-key or unique-constraint index.** `DROP INDEX` fails. The tool must name
   the constraint and refuse the bare drop.
4. **The index supports a foreign-key cascade.** Zero scans on the referencing table do not prove the
   index is unnecessary; a cascade may use it. The output names the possible FK support as a reason,
   not a certainty.
5. **Two indexes look equal but one has a predicate, an expression, a different opclass, a different
   collation or different included columns.** They are not duplicates. The tool must not recommend a
   drop.
6. **A failed `CREATE INDEX CONCURRENTLY` leaves an invalid index.** It is invisible to the planner
   but still occupies space and is maintained. The tool must classify it as invalid and offer a
   reindex or concurrent drop, not "unused".
7. **A partitioned table has a parent index and per-partition indexes.** The parent and the children
   are different objects. The tool must not call a child a duplicate of the parent.
8. **A bloated index with no `pgstattuple` extension.** The bloat class is not measured, with the
   reason; the tool must not print "not bloated".
9. **A tiny table with a zero-scan index.** The planner may choose a sequential scan forever; the
   index still costs writes. The output says "small table" as an explanation, not a certainty.
10. **A table that has had no queries at all.** Zero scans on every index does not mean the table's
    indexes are waste; the table may be a lookup table used rarely. The output names the idle table.

## Defects to re-inject

Each is a patch that must make its named test fail again.

1. Treat a constraint-owned index as an ordinary unused index, producing `DROP INDEX`.
2. Ignore `pg_stat_database.stats_reset`/server start and call an index unused over a zero-length or
   unknown window.
3. Ignore standby-only usage and recommend a drop from primary-only stats.
4. Compare duplicate indexes without the predicate, expression, opclass, collation or included
   columns.
5. Classify an invalid index as an ordinary unused index and omit the reindex/drop distinction.
6. Print "not bloated" when `pgstatindex` is unavailable.
7. Print an unquoted or unqualified index name, or one assembled with `format('%s')` and no
   `quote_ident`.
8. Treat a partition child index as a duplicate of the parent index.
9. Report a duplicate group when the two indexes are only prefix/overlap related.
10. Use `idx_scan = 0` as a pass/fail threshold with no window.

## Fixtures needed

- Single-node PostgreSQL 14 and 18.
- A table with: a primary key, a unique constraint, an exclusion constraint, a foreign key with and
  without a supporting index, a plain B-tree, a partial index, an expression index, an index with
  included columns, an index with a non-default opclass, and two exact duplicates.
- A failed `CREATE INDEX CONCURRENTLY` that leaves an invalid index.
- A partitioned table with a parent index and per-partition indexes.
- A large enough table to measure `pgstatindex` meaningfully, plus a tiny table.
- A standby with a query that uses an index the primary's stats call unused.
- A controlled `pg_stat_reset()` and an index created after it.
- A host without the `pgstattuple` extension, to exercise the not-measured path.
- A deterministic fixture generator and a stable comparison method, so samples and tests can be
  replayed.

## What it must say it cannot see

- Index usage on a standby it is not connected to. Primary statistics do not include standby reads.
- Index creation time. PostgreSQL has no catalog creation timestamp; the stats window is not the
  index's lifetime.
- Whether a zero-scan index is needed by a rare, future or seasonal query.
- Write cost directly. It can measure size and structure; it cannot know the application's write
  rate or the index's share of WAL.
- Bloat when `pgstattuple`/`pgstatindex` is absent or not readable. That class is `not_measured`,
  never a clean result.
- Use by another database. Statistics are per database; the tool runs in one database at a time.
- Use by an external tool, a logical replica or a query that never ran during the window.
- Whether a drop is safe for future plans. It prints the statement; it does not simulate the planner.
- The storage layer, cache behaviour and the real space reclaimed by a drop or reindex.
- The reason a statistics reset happened, or who reset it.

## Grants and safety

- Read-only catalogue and statistics functions.
- `pg_monitor`/`pg_read_all_stats` for the full picture; without them, the output says which rows
  are hidden and never guesses.
- `pgstattuple` is an optional dependency. If it is not installed, `pgstatindex` is not measured and
  the row says why. The tool does not create extensions.
- The tool never runs `DROP INDEX` or `REINDEX`. It only prints statements for a person to review.
- No credentials, no external service, no restart.

## Stages and acceptance tests

1. **Skeleton.** Control file, `0.1.0`, schema, grants matrix, lint, PGXN metadata, CI, no detector
   logic. Acceptance: install/drop on 14 and 18; the extension has no privilege beyond read-only;
   `CREATE EXTENSION` fails cleanly below 14 if the family policy requires it.
2. **Diagnose, unused and validity.** `pg_stat_user_indexes`, `pg_index`, `pg_class`,
   `pg_constraint`, stats window. Acceptance: one test per reason the unused claim may be wrong; a
   constraint index is never a drop candidate; an invalid index is classified as invalid; every
   not-measured path has a named reason.
3. **Diagnose, duplicate and bloat.** Exact duplicate groups; `pgstatindex` when available.
   Acceptance: predicate/expression/opclass/collation/INCLUDE differences are not duplicates;
   partition parent and child are separate; no `pgstattuple` yields a not-measured bloat row.
4. **Act.** `index_waste_command()` for drop, concurrent drop and reindex. Acceptance: no statement
   is executed; identifiers are quoted and schema-qualified; constraint-owned indexes produce no
   bare drop; invalid and duplicate recommendations are distinct; a dry-run output is deterministic.
   **Implemented in 0.1.0 Stage 4:** the main function, the `oid` bloat overload, the refusal rows,
   the opt-in no-scan path and `test/04_command.sql`.
5. **Detect and Review.** Sample/history and alerts. Acceptance: a new invalid or duplicate index
   alerts; a fixed index clears; an unreadable class does not clear; a sample re-run is
   byte-identical for the same fixture; a missing stats reset does not become a false unused alert.
6. **Fixtures, standby and benchmark.** Acceptance: the standby-only trap is recorded as not visible
   from primary; the bloat numbers match `pgstatindex`; upgrade/drop/uninstall leave no survivors;
   the measured output is stable on 14 to 18.

## Decisions approved on 2026-11-04

All twelve recommendations were approved. They are recorded here as decisions, not open questions.

1. **v0.1 scope:** Diagnose and Act. Detect and Review arrive in v0.2 (shipped in 0.2.0).
2. **Measured bloat:** the optional `pgstattuple` dependency is allowed; when it is absent the bloat class is `not_measured`, never a clean result.
3. **The word "bloated":** one fixed, documented rung with the raw `pgstatindex` numbers always shown. The rung is fixed, not configurable.
4. **Zero-scan indexes:** review-only by default. A drop statement appears only with an explicit opt-in, never as the default answer.
5. **Constraint-owned indexes:** name the constraint and stop. v0.1 does not print `ALTER TABLE ... DROP CONSTRAINT`.
6. **Duplicates:** exact duplicates only. Prefix and overlapping indexes are separate evidence, not this class.
7. **Partitioned indexes:** one row per child plus a parent summary, with no aggregate drop.
8. **Standby-only use:** v0.1 says it is not visible and keeps zero-scan observations review-only. A second connection was planned for v0.2 and is still open after 0.2.0.
9. **Observed window:** at least 30 days or one full business cycle. A shorter window is an observation, not an unused classification.
10. **Detect and Review:** v0.2. v0.1 must say it is not yet a full family member until v0.2 exists.
11. **Public shape:** functions only: `index_waste()`, `index_waste_text()` and `index_waste_command()`. A view can follow if a reader needs one.
12. **Overlap with `pg_bloat_cause`:** no code dependency. Documentation may cross-reference the two questions.
