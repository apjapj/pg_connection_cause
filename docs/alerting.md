# pg_connection_cause alerts and history

pg_connection_cause 0.2.0 samples who holds the client connection slots and sends family alerts on
the `connection_cause` channel, in the shared format every tool of the family uses (five required
keys, `level` and `previous_level`, one `alerting` and one `cleared` per incident).

```sql
SELECT * FROM connection_cause_sample();      -- one sample, on the primary, from cron (every minute)
SELECT connection_cause_notify();             -- alerting for each holder that piled up in that sample
SELECT connection_cause_notify_resolved();    -- cleared for each holder that came back down
SELECT * FROM connection_cause_prune('7 days');   -- once a day
```

Both alert functions read the **latest sample**, never `pg_stat_activity`, so an alert always
describes a recorded moment that `connection_cause_at()` can show again later. On a standby the
sampler and both alert functions refuse with an error: a standby cannot write.

## What is stored

One snapshot row per sample (the caps and the number of rows that could not be attributed) and one
history row per role, database, application and state: the session count, the oldest session age
and, for idle in transaction, the oldest transaction age. No pid, query text, parameter, client
address, host or credential. The names are stored as text: an OID would resolve to the same name, so
it would hide nothing. The three tables are closed to PUBLIC. Grant SELECT only to the roles that may
see which roles, databases and applications were connected and when.

Retention is the operator's choice; nothing prunes by itself. `connection_cause_prune()` keeps 7
days by default. Deleted rows remain in backups, WAL and replicas until those age out.

## Review

| Function | Answers |
|---|---|
| `connection_cause_at(moment, max_gap)` | who held the slots at that moment: the nearest sample at or before it, no further back than `max_gap` (15 minutes by default); `not established` otherwise |
| `connection_cause_trend(window)` | each holder (all states together) across the window: samples present, peak, when, share of the server limit at the peak, latest count |

`pg_limit_runway` records the connection peak and its time. To see who held the slots then, pass that
time to `connection_cause_at()`.

## What alerts

| `alert` | Starts when, in the latest sample | Escalates | Subject | Clears when |
|---|---|---|---|---|
| `holder piling up` | one holder (role, database, application, all states together) holds at least 25 percent of the server limit and at least 5 sessions | when it reaches the next rung: 50, 75, 90 percent | `connections held by role <role>, database <database>, application <application>` | it holds under 12.5 percent, or has no session, in a sample that attributed every row |

The server limit is `max_connections` less `superuser_reserved_connections` and, from PostgreSQL 16,
`reserved_connections`. The rungs are fixed product rules. Each is measured against the rung reached
at the **last notification**, so a holder that grows a little every minute does not page every
minute. The clear threshold is half the onset, so a holder hovering at 25 percent does not flap.

## What does not alert, and why

- **The server running out of slots.** That is `pg_limit_runway`'s connection limit, headroom and
  projected date. These alerts are about attribution: which holder took the share.
- **A holder under 5 sessions.** On a small server a quarter of the slots can be two sessions.
- **A sample with unattributed rows.** Without `pg_read_all_stats` the sampler cannot see another
  role's sessions; such a sample can raise an alert for what it does see but clears nothing.

## Payloads

Key set and order as shipped; values illustrative.

```json
{"tool":"pg_connection_cause","channel":"connection_cause","event":"alerting",
 "subject":"connections held by role app, database shop, application web","sampled_at":"2027-01-04T03:10:00.412+00:00",
 "level":2,"previous_level":1,"alert":"holder piling up","object":"[\"app\", \"shop\", \"web\"]",
 "role_name":"app","database_name":"shop","application_name":"web","connections":55,"idle":40,
 "idle_in_transaction":9,"active":6,"server_limit":97,"share_of_limit":0.567,"rung":0.50,
 "sample_time":"2027-01-04T03:10:00+00:00"}
```

```json
{"tool":"pg_connection_cause","channel":"connection_cause","event":"cleared",
 "subject":"connections held by role app, database shop, application web","sampled_at":"2027-01-04T03:40:00.120+00:00",
 "level":2,"alert":"holder piling up","object":"[\"app\", \"shop\", \"web\"]","role_name":"app",
 "database_name":"shop","application_name":"web","connections":8,"peak_value":61,
 "first_seen":"2027-01-04T03:02:00.301+00:00",
 "reason":"the holder has 8 sessions, under 12.5 percent of the server limit of 97",
 "sample_time":"2027-01-04T03:40:00+00:00"}
```

Any role that can connect to the database can `LISTEN` on the channel, and the payload names the
role, database and application. Role and database names are readable by every role in the catalogs;
another role's `application_name` is not, without `pg_read_all_stats`. Run the alert pair only where
that is acceptable, as for `pg_lock_tree`'s alerts, which carry `application_name` too.

`sampled_at` is the `NOTIFY` time, as the family contract defines it. `sample_time` is this tool's own
key: the sample the alert was read from. `object` is the holder as a JSON array of role, database and
application, so names that contain separators stay unambiguous. `peak_value` is the most sessions the
holder had while the alert stood.
