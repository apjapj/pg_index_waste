# Security policy

## Supported versions

| Version | Supported | Why |
|---|---|---|
| 0.1.0 | **yes** | the current tree; the first tag is still a release-owner decision |

Fixes are made on `main` and released as a new version. Released tags are not edited.

## Reporting a vulnerability

**Do not open a public issue.** There are two ways to report privately, and either is fine.

**By e-mail: security@slonik.vip.** This works today, and it keeps working:
the address does not depend on anything about this repository.

**By GitHub:** the **Report a vulnerability** button, on this repository's Security tab, under
Advisories. A report there is a private advisory that only you and the maintainers can see, and you
are credited on it. GitHub offers this on public repositories only, so it appears here once this
repository is public; the e-mail above is the channel that works either way.

Either way, please include the pg_index_waste version (`SELECT extversion FROM pg_extension WHERE
extname = 'pg_index_waste'`), the PostgreSQL major version, the roles the statements ran as and its
grants, and the smallest set of statements that shows the problem.

You will get an acknowledgement within 7 days. This is a small project maintained in spare time, so
there is no fixed date for a fix; you will be told what is planned, and credited in the CHANGELOG
unless you ask not to be.

## What counts

pg_index_waste is pure SQL and runs inside the database with the privileges INSTALL.md describes, so
the issues that matter most are about privilege:

- a role reading something its grants should hide, for example index statistics or session details
  without `pg_read_all_stats`;
- the opt-in `index_waste_bloat()` reader used to read an index outside the documented
  `pgstattuple` surface, or without the `EXECUTE` and `pg_stat_scan_tables` grants INSTALL.md
  describes;
- a role able to execute a reader without the grant INSTALL.md says it needs;
- an extension function that runs with more privilege than the caller (`SECURITY DEFINER`) or changes
  a grant silently.

Index metadata and statistics shown to a role that is entitled to see them is not a vulnerability,
and neither is a monitoring query's cost on a large server; those are ordinary issues.
