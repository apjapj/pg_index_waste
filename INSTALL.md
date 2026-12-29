# Installing pg_index_waste

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Reads | `pg_index`, `pg_class`, `pg_namespace`, `pg_am`, `pg_constraint`, `pg_stat_user_indexes`, `pg_stat_user_tables`, `pg_stat_database` and `pg_stat_progress_create_index`. |
| Writes | Only its own `index_waste_snapshot`, `index_waste_history` and `index_waste_alert` tables, and only from the sampler and the two alert functions. |
| Optional | `pgstattuple`, for a measured `pgstatindex()` reading. The tool never installs or creates it. |

## Install

```bash
git clone <this repository>
cd pg_index_waste
sudo make install
```

```sql
CREATE EXTENSION pg_index_waste;
```

The extension files must be on the server. Managed services that do not allow this are not promised.

## Alternative script pair

After `make install`, the same extension can be created or removed with:

```bash
psql -f scripts/sql/install.sql
psql -f scripts/sql/uninstall.sql
```

This is a convenience pair, not a managed-service script route. The generated route with no
`CREATE EXTENSION` is a later stage.

## Grants matrix

0.2.0 adds the weekly foreign-key check `index_waste_fk_missing()`, the sampler, `index_waste_sample(timestamptz)`, `index_waste_prune(interval)`, the reader
`index_waste_scans_still(interval)`, and the alert pair `index_waste_notify(interval)` and
`index_waste_notify_resolved()`. Grant those to the role that runs the schedule, together with
`SELECT, INSERT, UPDATE, DELETE` on the three tables; a reporting role needs only `SELECT` on the
history and `EXECUTE` on the readers.

The 0.1.0 Stage 4 readers and the Act command are unchanged: `index_waste(interval)`,
`index_waste_text(interval)`, the opt-in `index_waste_bloat(oid)`, `index_waste_command(interval, boolean)`
and the opt-in bloat overload `index_waste_command(oid)`. The Act command returns one reviewed
statement and never runs it. The default keeps no-scan rows review-only; pass `p_include_unused` as
`true` to print a drop candidate.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `pg_read_all_stats` | monitoring role, optional | see other roles' index statistics and session details | hidden details are `not established`; the basic catalog findings remain |
| `index_waste(interval)`, `index_waste_text(interval)` | `EXECUTE` to the monitoring role | the ranked findings and the sentences | refused |
| `index_waste_bloat(oid)` | `EXECUTE` to the monitoring role | one opt-in bloat measurement | refused |
| `index_waste_command(interval, boolean)` | `EXECUTE` to the monitoring role | the reviewed drop/reindex statements and the refusals | refused |
| `index_waste_command(oid)` | `EXECUTE` to the monitoring role | the opt-in measured-bloat reindex | refused |
| `pgstattuple` and `pgstatindex()` | optional, granted separately by the operator | the measured bloat class | the bloat class is `not measured` |
| `index_waste_sample(timestamptz)`, `index_waste_prune(interval)` | `EXECUTE`, plus `SELECT, INSERT, UPDATE, DELETE` on `index_waste_snapshot` and `index_waste_history`, to the scheduling role | record and prune history | refused |
| `index_waste_scans_still(interval)` | `EXECUTE` and `SELECT` on the two history tables | since when each index's scans have not moved | refused |
| `index_waste_notify(interval)`, `index_waste_notify_resolved()` | `EXECUTE`, plus `SELECT` on the history tables and `SELECT, INSERT, DELETE` on `index_waste_alert` | send and clear family alerts | refused |
| `index_waste_fk_missing()` | `EXECUTE` to the monitoring role | the weekly foreign-key check and its statements | refused |
| history tables | no grant from the extension | the sampler writes them with the caller's rights | refused |

No extension-owned function may be executable by `PUBLIC`. Everything runs with the caller's rights
and nothing is `SECURITY DEFINER`. The readers and the command write nothing and execute nothing. The
bloat reader finds an installed `pgstatindex()` by its catalog schema, so `pgstattuple` may live in
`public` or another schema.

## Uninstall

```sql
DROP EXTENSION pg_index_waste;
```

`DROP EXTENSION` removes the history and the standing alerts with it. `pg_dump` keeps the history
rows, because the two history tables are marked as configuration tables; standing alerts are not
dumped, so a restored database sends each current alert once more. The uninstall
check proves a clean drop, including the sampler, the alerts and their tables.

## Upgrade

```sql
ALTER EXTENSION pg_index_waste UPDATE TO '0.2.0';
```

The update adds the tables and functions and replaces `index_waste()` in place with the foreign-key
fix; its signature is unchanged, so existing grants on it stay.

## What it never does

It never runs `DROP INDEX` or `REINDEX`; `index_waste_command()` returns the statements and the
operator runs one. It never drops a constraint-owned index or prints `ALTER TABLE ... DROP CONSTRAINT`;
it names the constraint. It never creates, installs or configures `pgstattuple`, and it never reads
table rows. It never claims that a zero scan count proves an index is unused.
