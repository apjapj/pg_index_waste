# pg_index_waste

**Which indexes cost more than they give?**

Part of the pg_incident_watch family. Pure SQL, PostgreSQL 14 and later, no restart, no
`shared_preload_libraries`. Status: **0.1.0, the first public release**; Detect and Review arrive
in v0.2, and until then it sends no family alerts.

## What it does

The extension reports indexes whose cost is not repaid: invalid indexes left by a failed
concurrent build, exact duplicates, indexes with no scans in the observed window, and a measured
bloat reading when the caller asks for one. Every unused claim carries the reasons it may be wrong,
including a standby, a statistics reset, a constraint, a foreign-key cascade and a seasonal query.

`index_waste()` ranks the findings, `index_waste_text()` renders them as sentences, and
`index_waste_command()` prints one reviewed `DROP INDEX CONCURRENTLY` or `REINDEX INDEX
CONCURRENTLY` statement. The command is never run by the extension. A no-scan index stays
review-only unless the caller passes the explicit opt-in; a constraint-owned or uncertain row gets
no statement.

The optional `pgstattuple` extension supplies the measured bloat reading; when it is absent, that
class says `not_measured`, never a clean result. No sibling is required.

Stage 2 shipped `index_waste()` and `index_waste_text()` for invalid indexes and indexes with no
scans in the observed window. Stage 3 adds exact duplicate groups and the opt-in `index_waste_bloat()`
measurement. Stage 4 adds `index_waste_command()`: invalid indexes get `REINDEX INDEX CONCURRENTLY`,
duplicate non-keepers get `DROP INDEX CONCURRENTLY`, and no-scan rows stay review-only unless the
caller explicitly opts in. Constraint-owned, partitioned and uncertain rows get no statement. Every
no-scan row carries the reasons it may be wrong. There is no history table or alert. The approved
design is in [docs/design.md](docs/design.md).

## Install

```bash
git clone <this repository>
cd pg_index_waste
sudo make install
```

```sql
CREATE EXTENSION pg_index_waste;
```

The Stage 2 and Stage 3 readers and the Stage 4 Act command are installed; there is no history
table or alert. The grants are in [INSTALL.md](INSTALL.md). A small install and uninstall script pair
is in `scripts/sql/`.

## The family

This tool answers one question and installs independently. The family's alert contract and the other
tools are in the pg_incident_watch umbrella. The product name of any commercial tool reviewed in the
landscape pages is internal and does not appear here.

## Development

```bash
make lint              # database-free checks and the negative contract check
make prove             # pgTAP, against a database with the extension installed
make defects PG=18     # re-inject each recorded defect and require its test to fail
make bench-overhead    # the stated zero-scan fixture, with a self-check
make check-upgrade     # install, drop and reinstall at the current version
make check-uninstall   # DROP EXTENSION leaves no function or relation
./ci/job.sh 14         # a scratch server in Docker, on PostgreSQL 14
./ci/job.sh 18         # a scratch server in Docker, on PostgreSQL 18
```

The design is in [docs/design.md](docs/design.md). The Diagnose readers read index statistics, not
table rows. Every release is tested on PostgreSQL 14, 15, 16, 17, 18 and 19.0.
