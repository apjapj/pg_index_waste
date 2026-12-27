# pg_index_waste changes

## 0.1.0 - unreleased

The first public release.

- Skeleton only: control file, empty extension script, install and uninstall script pair, planned
  grants matrix, no-`PUBLIC` grant test, lint, PGXN metadata, CI and the negative contract check.
- Stage 2 Diagnose: `index_waste()` reports invalid indexes and indexes with no scans in the observed statistics window, with the statistics window, size, constraint ownership, certainty, every reason the no-scan claim may be wrong, and every unknown. `index_waste_text()` renders the same rows. A no-scan row is never a drop candidate; a constraint index is never a drop candidate.
- Stage 3 Diagnose: exact duplicate groups with predicate, expression, opclass, collation, sort and INCLUDE differences kept separate; the duplicate side names its keeper. `index_waste_bloat(oid)` is the opt-in `pgstatindex` measurement; without `pgstattuple` it returns not measured with the reason and no verdict. Partition parent and child indexes remain separate.
- Stage 4 Act: `index_waste_command(interval, boolean)` returns one reviewed `DROP INDEX CONCURRENTLY` or `REINDEX INDEX CONCURRENTLY` statement per candidate and never runs it. Invalid indexes get a concurrent reindex; duplicate non-keepers get a concurrent drop; no-scan indexes stay review-only unless the caller explicitly opts in. Constraint-owned, partitioned and uncertain rows get no statement; the row names the constraint or the reason. `index_waste_command(oid)` is the opt-in measured-bloat reindex and returns no statement when `pgstatindex` did not measure the index.
- No history or alert table; Detect and Review are v0.2.
- `pgxn.toml` carries the approved public maintainer.
