# pg_index_waste changes

## 0.2.0 - 2026-12-29

Detect and Review. Update from 0.1.0 with `ALTER EXTENSION pg_index_waste UPDATE TO '0.2.0'`.

- Review: `index_waste_sample(timestamptz)` records one snapshot header and one history row per user
  index: identity, validity, scans, tuples read, size, constraint, duplicate keeper and the
  `index_waste()` kind. The header keeps the statistics window start and any class the sample could
  not read: without `pg_read_all_stats` an index build cannot be told from a failed one, and that gap
  is recorded. `index_waste_prune(interval)` deletes old samples; the default keeps 90 days.
  `index_waste_scans_still(interval)` shows since when each index's scan counter has not moved,
  proved within one statistics window only.
- Detect: `index_waste_notify(interval)` sends `alerting` on the `index_waste` channel, once per new
  invalid index (only when the sample is certain), new exact duplicate, or index that had scans and
  then none for a full window (30 days by default). `index_waste_notify_resolved()` sends `cleared`
  once when the index is gone, valid again, no longer a duplicate, or records a scan. A statistics
  reset neither clears nor re-alerts. The payloads follow the family contract: binary, `level` 1,
  `previous_level` null on onset and absent on the clear, no query text.
- Weekly check: `index_waste_fk_missing()` lists foreign keys with no usable index on the
  referencing columns (a valid, non-partial B-tree whose leading key columns are the foreign-key
  columns in any order, or a one-column hash), with the delete and update actions, both table sizes,
  the reasons it may not matter, and one `CREATE INDEX CONCURRENTLY` statement, returned and never
  run. A partitioned table is covered by a partitioned index on the parent or by a covering index on
  every leaf partition (columns matched by name); otherwise its row names the partitions without one
  and offers no statement. Partitions are not reported again.
- The history has an index on `(index_oid, idx_scan, sampled_at)`, and `index_waste_scans_still()`
  makes one probe of it per index in the latest sample, so the cost follows the number of indexes, not
  the length of the history. With 2000 indexes, on PostgreSQL 14 and 19: about 30 to 45 ms at 300
  hourly samples (600,000 rows) and 50 to 60 ms at the default 90 days (4.3 million rows), where the
  first draft took 0.7 to 1.4 s and 15 to 28 s. `index_waste_notify()` adds 50 to 90 ms to that.
  `test/08_history_cost.sql` holds the reader to at least five times the draft's speed.
- The extension's own history tables and their indexes are left out of `index_waste()`, the
  sampler and `index_waste_fk_missing()`; its history index used to show as `no scans recorded`.
- Fix: a primary or unique key that a foreign key references was returned twice by `index_waste()`
  when it had no scans, and the second row named the foreign key as its owner. The constraint join
  now reads only primary-key, unique and exclusion rows.
- The 0.1.0 full script moved to `previous/`, so the stage contract reads only the default version;
  `check-upgrade.sh` now compares an upgraded 0.1.0 with a fresh 0.2.0.
- Recorded defects: five more, all against `test/06_detect_review.sql`.
- Template files re-synced from the extension template, including the contract check that skips
  update scripts.

## 0.1.0 - 2026-12-27

The first public release.

- Skeleton only: control file, empty extension script, install and uninstall script pair, planned
  grants matrix, no-`PUBLIC` grant test, lint, PGXN metadata, CI and the negative contract check.
- Stage 2 Diagnose: `index_waste()` reports invalid indexes and indexes with no scans in the observed statistics window, with the statistics window, size, constraint ownership, certainty, every reason the no-scan claim may be wrong, and every unknown. `index_waste_text()` renders the same rows. A no-scan row is never a drop candidate; a constraint index is never a drop candidate.
- Stage 3 Diagnose: exact duplicate groups with predicate, expression, opclass, collation, sort and INCLUDE differences kept separate; the duplicate side names its keeper. `index_waste_bloat(oid)` is the opt-in `pgstatindex` measurement; without `pgstattuple` it returns not measured with the reason and no verdict. Partition parent and child indexes remain separate.
- Stage 4 Act: `index_waste_command(interval, boolean)` returns one reviewed `DROP INDEX CONCURRENTLY` or `REINDEX INDEX CONCURRENTLY` statement per candidate and never runs it. Invalid indexes get a concurrent reindex; duplicate non-keepers get a concurrent drop; no-scan indexes stay review-only unless the caller explicitly opts in. Constraint-owned, partitioned and uncertain rows get no statement; the row names the constraint or the reason. `index_waste_command(oid)` is the opt-in measured-bloat reindex and returns no statement when `pgstatindex` did not measure the index.
- No history or alert table; Detect and Review are v0.2.
- `pgxn.toml` carries the approved public maintainer.
