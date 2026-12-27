# Installing pg_index_waste

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Reads | `pg_index`, `pg_class`, `pg_namespace`, `pg_am`, `pg_constraint`, `pg_stat_user_indexes`, `pg_stat_user_tables`, `pg_stat_database` and `pg_stat_progress_create_index`. |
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

v0.1.0 Stage 4 ships three Stage 3 readers and the Act command: `index_waste(interval)`,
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
| any table | none in v0.1 | v0.1 writes nothing and keeps no history | not applicable |

No extension-owned function may be executable by `PUBLIC`. Everything runs with the caller's rights
and nothing is `SECURITY DEFINER`. The readers and the command write nothing and execute nothing. The
bloat reader finds an installed `pgstatindex()` by its catalog schema, so `pgstattuple` may live in
`public` or another schema.

## Uninstall

```sql
DROP EXTENSION pg_index_waste;
```

The v0.1 extension has no history to lose. The uninstall check proves a clean drop, including the
Act command.

## What it never does

It never runs `DROP INDEX` or `REINDEX`; `index_waste_command()` returns the statements and the
operator runs one. It never drops a constraint-owned index or prints `ALTER TABLE ... DROP CONSTRAINT`;
it names the constraint. It never creates, installs or configures `pgstattuple`, and it never reads
table rows. It never claims that a zero scan count proves an index is unused.
