# pg_connection_cause

**Who is using all the connections?**

![Terminal output of pg_connection_cause on PostgreSQL 18: six idle web sessions that no timeout closes and an idle-in-transaction import session, grouped by role and application, and the terminate command with what the client loses.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_connection_cause.png)

Part of the pg_incident_watch family. Pure SQL, PostgreSQL 14 and later, no restart, no
`shared_preload_libraries`.

## What it does

The extension ranks the live client sessions that hold connection slots, by role, database,
application and state, and says what keeps each group alive and what it would cost to release it.

| Function | What a DBA learns that `pg_stat_activity` does not say |
|---|---|
| `connection_cause()` | the ranked holder groups with their caps; how many of a group's active sessions wait on a lock or another event; and the timeout that would release the group (`idle_session_timeout`, `idle_in_transaction_session_timeout` or `statement_timeout`), with where it is set: role in database, role, database or server. "No timeout applies" means the server will never close those sessions |
| `connection_cause_text()` | the same rows as sentences, with certainty and caveats |
| `connection_cause_sessions()` | the pids in one visible group, to choose one for Act; when this role cannot attribute some sessions, one `not established` row says how many are hidden, so a short list is never read as complete |
| `connection_cause_pools(idle_over)` | per application, how many sessions work against how many sit idle, and how many have been idle for at least `idle_over` (10 minutes by default): a pool larger than its work, or a leak |
| `connection_cause_timeout_preview(idle, idle_in_transaction)` | if `idle_session_timeout` or `idle_in_transaction_session_timeout` were set to these values: per idle group, how many sessions have already been idle that long, and whether a server-wide value reaches the group or a role or database setting wins. Nothing is set. A changed value does not end a session that is already idle; it ends it only after its next command (measured on PostgreSQL 14 and 19) |
| `connection_cause_churn()` | per database, sessions abandoned by the client, ended on a fatal error or killed, since the statistics were reset: clients that vanish without closing their connection |
| `connection_cause_command(pid)` | the least destructive release command for one session, with its cost and what the client loses; printed, never run. It gives the command only when the server would let the caller run it: its own sessions, a role it inherits, or `pg_signal_backend` for any non-superuser session |
| `connection_cause_at(moment)` | (0.2.0, from the sampled history) who held the slots at a past moment, such as 03:10 last night, from the nearest earlier sample |
| `connection_cause_trend(window)` | (0.2.0) each holder's peak across the window, when it was, and its share of the server limit |

Rows that cannot be classified are reported once with a separate `unattributed_rows` count; they are
never silently dropped. Each row carries a certainty (`measured`, `derived` or `not established`) and
the caveats that weaken it.

## Example

Six idle web sessions, one import holding a transaction open, one busy web query:

```sql
SELECT rank, role_name AS role, application_name AS app, state, connections,
       release_timeout, release_timeout_source AS source
  FROM connection_cause() WHERE rank IS NOT NULL;
```

```text
 rank | role  |      app       |        state        | connections | release_timeout | source
    1 | web   | shop-web       | idle                |           6 |                 | server
    2 | batch | nightly-import | idle in transaction |           1 | 00:10:00        | role
    3 | web   | shop-web       | active              |           1 |                 | server
```

No `idle_session_timeout` applies to the web pool, so the server never closes those six sessions;
the import is closed after ten minutes by its role's setting.

```sql
SELECT application_name AS app, sessions, active, idle, idle_over, finding
  FROM connection_cause_pools('1 second');
```

```text
      app       | sessions | active | idle | idle_over |                              finding
 shop-web       |        7 |      1 |    6 |         6 | 6 of 7 sessions have been idle for at least 00:00:01; 1 working now
 nightly-import |        1 |      0 |    0 |         0 |
```

```sql
SELECT action, command, loses
  FROM connection_cause_command(148, '5 minutes', '0 seconds');
```

```text
  action   |              command              |                        loses
 terminate | SELECT pg_terminate_backend(148); | uncommitted work is lost; the client must reconnect
```

The command is printed, never run.

## Optional siblings

Three family tools add to the answer when they are installed. Each is read only through its
documented function, with the caller's rights. Without it, the basic rows are the same, and the
reader says `not installed`, `not supported` or `not established` instead of a value.

| Reader | Sibling | Adds |
|---|---|---|
| `connection_cause_limits()` | `pg_limit_runway` 0.7.0 or later | the connection headroom for the server and for each role or database limit; `value_basis` says whether the value is the count now or a sampled peak |
| `connection_cause_blockers()` | `pg_lock_tree` 1.5.3 or later | the root blocker that lock waiters queue behind, and how many sessions it blocks; never its query text. The Act command for a session that is a root blocker says how many sessions queue behind it |
| `connection_cause_vacuum_holders()` | `pg_bloat_cause` 0.7.0 or later | the sessions holding back vacuum; the Act command for such an idle transaction says that ending it also frees vacuum |

`pg_limit_runway` owns the connection limit, headroom and the projection to exhaustion; this tool
shows its finding beside the cause and does not compute its own.

## History and alerts (0.2.0)

`connection_cause_sample()`, run from cron every minute on the primary, records the session count per
role, database, application and state: names and counts only, no pid, query text or client address,
in tables closed to PUBLIC. `connection_cause_prune()` keeps 7 days by default; nothing prunes by
itself. `connection_cause_notify()` sends a family alert on the `connection_cause` channel when one
holder takes a quarter of the server limit, and again at a half, three quarters and 90 percent;
`connection_cause_notify_resolved()` clears it. What alerts, what does not, and the payloads are in
[docs/alerting.md](docs/alerting.md). The design is in [docs/design.md](docs/design.md).

## Install

```bash
pgxn install pg_connection_cause
```

or from a clone of this repository:

```bash
sudo make install
```

```sql
CREATE EXTENSION pg_connection_cause;
```

Requirements: PostgreSQL 14 or later, a superuser for `CREATE EXTENSION`, and the extension files
on the server. A monitoring role needs `pg_read_all_stats` to attribute other roles' sessions, and
`EXECUTE` on the functions it uses; [INSTALL.md](INSTALL.md) has the grants. PostgreSQL 13 and older
are not supported.

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_connection_cause is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| [pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| [pg_query_regress](https://github.com/apjapj/pg_query_regress) | What got slower since yesterday? |
| [pg_index_waste](https://github.com/apjapj/pg_index_waste) | Which indexes cost more than they give? |
| [pg_slow_cause](https://github.com/apjapj/pg_slow_cause) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |
| [pg_upgrade_ready](https://github.com/apjapj/pg_upgrade_ready) | What will break when I upgrade? |
| [pg_privilege_drift](https://github.com/apjapj/pg_privilege_drift) | Who can do more than they should? |
| **pg_connection_cause** (this extension) | Who is using all the connections? |
| [pg_corruption_scope](https://github.com/apjapj/pg_corruption_scope) | What is damaged, and how far does it go? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Development

```bash
make lint              # database-free checks and the negative contract check
make prove             # pgTAP, against a database with the extension installed
make defects           # the Diagnose regression cases
./scripts/check-defects.sh --container 19   # each recorded defect, put back, must fail its test
make scenarios         # the recorded surprises, as text
make bench-overhead    # the stated dblink fixture; --force is passed by the target
make check-upgrade     # no older installable version; explicit update converges on a fresh install
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
make auth-guard        # local scratch-server tests for the test authentication guards
./ci/job.sh 18         # a scratch server in Docker, on PostgreSQL 18
```

`make auth-guard` is a local Docker check.

The design is in [docs/design.md](docs/design.md). No code here reads a client address or query text.
