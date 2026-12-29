# pg_index_waste alerts

pg_index_waste 0.2.0 sends family alerts on the `index_waste` channel, in the shared format described
in pg_incident_watch's `ALERTS.md`. A listener that already routes the other family tools on `tool`
and `subject` needs no new code.

## How it runs

Nothing is scheduled by the extension. A job runs, in order:

```sql
SELECT * FROM index_waste_sample();     -- record every user index now
SELECT index_waste_notify();            -- alerting for each new problem in that sample
SELECT index_waste_notify_resolved();   -- cleared for each problem that sample shows is over
```

Both alert functions read the **latest sample**, never the live catalogue, so an alert always
describes a change between two samples and a sample can be inspected afterwards.

## What alerts

| `alert` | Sent when | Subject | Cleared when |
|---|---|---|---|
| `invalid` | the latest sample has an invalid index and is certain it is not a build in progress | `invalid index <schema>.<index>` | the index is valid again or gone |
| `exact duplicate` | the latest sample marks the index as the non-keeper side of an exact duplicate | `duplicate index <schema>.<index>` | it is no longer a duplicate, or gone |
| `scans stopped` | the index had scans at some point in the history, and its scan counter has not moved for the whole window (default 30 days) | `idle index <schema>.<index>` | a scan is recorded after the alert, or the index is gone |

The subject is fixed when the alert starts and kept until it clears, so renaming the index does not
split one incident in two.

## What does not alert, and why

- **An index that never had a scan.** That is the `no scans recorded` finding from `index_waste()`,
  with all the reasons it may be wrong. Without a scan to stop, there is no change to announce.
- **A statistics reset.** The counter falls to zero, which proves nothing either way. A reset does
  not clear a standing `scans stopped` alert. The time since which a counter has been still is
  measured inside the current statistics window only, because within one window the counter only
  rises; after a reset the full window has to pass again before the alert can start.
- **An invalid index the sample cannot judge.** Without `pg_read_all_stats` the sampler cannot see
  `pg_stat_progress_create_index`, so a build in progress looks like a failed one. The sample records
  that gap in `index_waste_snapshot.gaps`, the history row says `not established`, and no `invalid`
  alert is sent.
- **Standby use.** Primary statistics do not include standby reads. A `scans stopped` alert says the
  primary stopped using the index, nothing more.

## Payloads

Binary, like pg_config_risk: `level` is 1, `previous_level` is null on `alerting` and absent on
`cleared`; there is no escalation. No query text and no index definition are sent. Key set and order
as shipped; values illustrative.

```json
{"tool":"pg_index_waste","channel":"index_waste","event":"alerting","subject":"idle index public.orders_status_idx",
 "sampled_at":"2026-12-28T13:00:02.418+00:00","level":1,"previous_level":null,"alert":"scans stopped",
 "schema_name":"public","table_name":"orders","index_name":"orders_status_idx","index_bytes":44040192,
 "idx_scan":1830,"duplicate_of":null,"still_since":"2026-11-20T13:00:00+00:00",
 "sample_time":"2026-12-28T13:00:00+00:00"}
```

```json
{"tool":"pg_index_waste","channel":"index_waste","event":"cleared","subject":"idle index public.orders_status_idx",
 "sampled_at":"2027-01-04T13:00:01.902+00:00","level":1,"alert":"scans stopped","schema_name":"public",
 "table_name":"orders","index_name":"orders_status_idx","reason":"a scan was recorded after the alert",
 "sample_time":"2027-01-04T13:00:00+00:00"}
```

`sampled_at` is the `NOTIFY` time, as the family contract defines it. `sample_time` is this tool's
own key: the sample the alert was read from. `duplicate_of` names the keeper of an exact duplicate;
`still_since` is the first sample in the current statistics window that shows the counter at its
present value, or the window start when the counter is zero.

## Retention

`index_waste_prune(interval)` deletes samples older than the interval; the default keeps 90 days.
Both alert functions and `index_waste_scans_still()` make one probe per index in the latest sample
into an index on `(index_oid, idx_scan, sampled_at)`, so the cost follows the number of indexes, not
the length of the history. With 2000 indexes on PostgreSQL 14 and 19, `index_waste_scans_still()`
took 30 to 45 ms at 600,000 history rows (300 hourly samples) and 50 to 60 ms at 4.3 million rows
(the default 90 days of hourly samples). Keep more history than the alert window: pruning the sample that proves when a counter stopped
moves `still_since` later and can delay a `scans stopped` alert.
