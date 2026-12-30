# pg_index_waste

**Which indexes cost more than they give?**

![Terminal output of pg_index_waste on PostgreSQL 18: an invalid index, an exact duplicate and an index with no scans recorded, each with its certainty; REINDEX and DROP INDEX CONCURRENTLY commands only for the certain ones.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_index_waste.png)

Part of the pg_incident_watch family. Pure SQL, PostgreSQL 14 and later, no restart, no
`shared_preload_libraries`. Status: **0.2.0**: Detect and Review on top of 0.1.0, so it now keeps
sampled history, sends family alerts and has a weekly check for foreign keys without an index.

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

`index_waste_sample()` records every user index at one instant: its scans, size, validity and
finding. `index_waste_notify()` then sends one family alert on the `index_waste` channel for each new
invalid index, each new exact duplicate, and each index whose scans stopped for a whole window, and
`index_waste_notify_resolved()` sends one clear when that is over. An index that never had a scan is
not alerted; it stays a no-scan finding for review. A statistics reset proves nothing, so it neither
clears nor raises the scans-stopped alert. `index_waste_scans_still()` shows, for each index, since
when its scan counter has not moved.

The weekly check `index_waste_fk_missing()` lists foreign keys whose referencing columns have no
usable index: deleting or changing a referenced key then scans the whole referencing table. Each row
says why it may not matter, and offers one `CREATE INDEX CONCURRENTLY` statement that it never runs.
A partial, invalid or non-B-tree index, or one where the key columns are not leading, does not count.
A partitioned table counts as covered when its parent has a partitioned index or every partition has
its own. The design is in [docs/design.md](docs/design.md); the alerts
are in [docs/alerting.md](docs/alerting.md).

## Quick start

```sql
CREATE EXTENSION pg_index_waste;
SELECT * FROM index_waste_text();      -- invalid, duplicate and no-scan indexes, with why each may be wrong
SELECT * FROM index_waste_command();   -- one reviewed statement per safe row; returned, never run
SELECT * FROM index_waste_bloat('orders_pkey'::regclass);  -- measured bloat, needs pgstattuple
SELECT * FROM index_waste_fk_missing();  -- weekly: foreign keys with no index, and a statement to add one
```

For history and alerts, sample on a schedule, then notify:

```sql
SELECT * FROM index_waste_sample();          -- one sample of every user index
SELECT index_waste_notify();                 -- alerting, once per new problem
SELECT index_waste_notify_resolved();        -- cleared, once per problem that is over
SELECT * FROM index_waste_scans_still();     -- since when each index's scans have not moved
SELECT * FROM index_waste_prune('90 days');  -- keep more history than the alert window
```

`index_waste_command(window, true)` also offers `DROP INDEX CONCURRENTLY` for no-scan indexes; without
that opt-in they stay review-only.

## Install

From PGXN:

```bash
pgxn install pg_index_waste
```

Or from a clone of this repository:

```bash
git clone https://github.com/apjapj/pg_index_waste
cd pg_index_waste
sudo make install
```

```sql
CREATE EXTENSION pg_index_waste;
```

The grants are in [INSTALL.md](INSTALL.md). A small install and uninstall script pair
is in `scripts/sql/`.

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_index_waste is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| [pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| [pg_query_regress](https://github.com/apjapj/pg_query_regress) | What got slower since yesterday? |
| **pg_index_waste** (this extension) | Which indexes cost more than they give? |
| [pg_slow_cause](https://github.com/apjapj/pg_slow_cause) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Development

```bash
make lint              # database-free checks and the negative contract check
make prove             # pgTAP, against a database with the extension installed
make defects PG=18     # re-inject each recorded defect and require its test to fail
make bench-overhead    # the stated zero-scan fixture, with a self-check
make check-upgrade     # 0.1.0 then ALTER EXTENSION UPDATE, compared with a fresh 0.2.0
make check-uninstall   # DROP EXTENSION leaves no function or relation
./ci/job.sh 14         # a scratch server in Docker, on PostgreSQL 14
./ci/job.sh 18         # a scratch server in Docker, on PostgreSQL 18
```

The readers read index statistics, not table rows. The sampler writes only its own history tables. Every release is tested on PostgreSQL 14, 15, 16, 17, 18 and 19.0.
