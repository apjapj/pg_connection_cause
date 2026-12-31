# pg_connection_cause: design note

**Status: approved on 2026-10-24; v0.1 Diagnose and Act released 2026-12-29 (0.1.0).**
**0.2.0 adds Detect and Review (built 2026-12-31; see "0.2.0: Detect and Review" below) and fixes the
Act permission check.**

## The question

**Who is using all the connections?**

The tool ranks the sessions that hold client connection slots and names the role, database,
application, state and age behind each group. It answers the cause of connection pressure, not the
limit itself.

`pg_limit_runway` owns the connection limit, the headroom and the projection to exhaustion. This tool
does not repeat that finding, does not alert on proximity to the limit and does not compute a date.
It uses the configured ceilings only to label which cap applies and to show current use as context.
The limit finding and its date stay in `pg_limit_runway`.

`pg_lock_tree` answers what is waiting on a lock, not what is holding connection slots.
`pg_bloat_cause` names transactions holding back vacuum, not the connection inventory.
`pg_stat_activity` shows the raw rows, but it does not group them, rank them, give a certainty or
print the least destructive release. This tool does.

It is pure SQL, PostgreSQL 14 and later, no restart and no `shared_preload_libraries`.

## Diagnose

`connection_cause()` returns one row per group of client sessions with the same role, database,
application and state, ranked by the number of slots held. `connection_cause_text()` renders the same
answer as short sentences. `connection_cause_sessions()` returns the individual pids in a visible
client group, so an operator can choose the exact session for Act; a hidden or not-established group
returns no pids. When the caller cannot attribute some sessions, the reader adds one `not established`
row with a NULL pid and the hidden count: without it, a role lacking `pg_read_all_stats` that asked
for a real group would get an empty answer that reads as "no sessions" (release audit CC-1,
2026-12-28).

Each row carries:

- the role, database, application and state;
- the number of client sessions in the group; a not-established row carries its row count in
  `unattributed_rows` and null in `connections`;
- the oldest session age, the oldest transaction age for `idle in transaction`, and the oldest pid;
- the caps that apply: server, role and database, with null where a role or database cap is not set;
- a **certainty** column and the unknowns that stop the claim being stronger.

The ranked holder rows are `derived`: their cap, ages and grouping come from the measured sessions.
The session reader is `measured` when the client session and its attributes are visible. The
not-established rows have their own reason in `unknowns`. The holder rows carry the global caveats in
`unknowns`; the text renderer prints the certainty and the caveats.

The ranking is by slots held first. The state order is the release order, least destructive first:
`idle`, then `idle in transaction`, then `active`. Within a state, the oldest age comes first. Role,
database and application break any remaining tie. The state order is deliberately not a claim that
idle sessions are harmless: an `idle in transaction` session holds a transaction and a snapshot, which
is why Act treats it separately.

`application_name` is grouped as `no application_name` when empty, rather than as null. A group is
never split by query text, because query text is not read.

The cap context shows every configured limit that applies to the group, with null where a role or
database limit is not set:

| Cap | Source | Rule |
|---|---|---|
| role | `pg_roles.rolconnlimit` | shown when not -1; the group is also under the server and database caps |
| database | `pg_database.datconnlimit` | shown when not -1; the group is also under the server cap |
| server | `max_connections`, `superuser_reserved_connections`, and `reserved_connections` on 16+ | ordinary client slots after the reserved slots are removed |

The caps are shown because they tell the reader whether 40 sessions is a lot. They are not a headroom
or a runway. A group under a role cap of 50 may have most of that cap consumed by other databases, so
the tool does not divide the group count by a cap and present it as a share. That arithmetic belongs
to `pg_limit_runway`, which reads the whole connection finding.

`pg_stat_database.numbackends` counts database-bound backends, not only client backends. It is read
as a cross-check against the visible database-bound rows in `pg_stat_activity`. A mismatch is reported
as `not established`, never silently reconciled.

### PostgreSQL 14 to 18

The query is version-neutral except for the reserved-slot setting.

| Item | 14 and 15 | 16 to 18 |
|---|---|---|
| `reserved_connections` | does not exist | exists |
| ordinary server cap | `max_connections - superuser_reserved_connections` | `max_connections - superuser_reserved_connections - reserved_connections` |
| `pg_stat_activity` columns used | present | present |
| `pg_stat_database.numbackends` | present | present |
| `backend_type` | present | present |

On 14 and 15 the numeric cap is `max_connections - superuser_reserved_connections`, and the holder
rows carry a caveat in `unknowns` that `reserved_connections` does not exist. They do not silently
treat a missing setting as a configured zero. On 16 and later it is included. The row never claims a
cap it could not read.

## What keeps a group alive

Added on 2026-12-28, before the first release, because a ranked `GROUP BY` of `pg_stat_activity`
alone is not worth installing. Each addition answers a question the raw view does not.

### Waits

`lock_waiting` counts the group's active sessions whose `wait_event_type` is `Lock`: they are queued
behind a heavyweight lock, not doing work. `other_waiting` counts active sessions waiting on any other
event (I/O, a lightweight lock, a timer, the client). A group of 80 active sessions with 75 waiting on
a lock is a pile-up behind one holder, not load. The holder row carries a caveat pointing to
`connection_cause_blockers()`. Idle states always wait on the client and are not counted.

### Release timeout

Each group gets the one timeout that would release it: `idle_session_timeout` for `idle`,
`idle_in_transaction_session_timeout` for the idle-in-transaction states, `statement_timeout` for
`active`. The value is the one the server applies at login, in its order: a setting for the role in
the database, then the role in every database, then the database for every role, then the server
value (`pg_db_role_setting`, then `pg_settings.reset_val`). A NULL value with a known source means no
timeout applies, and the text says the server will never close or cancel those sessions.

Not established:

- the server value underneath an override on the reading role or database: `reset_val` then shows
  the override, so the source is `not established` rather than a wrong server value;
- a value a client sets in its own session with `SET`; it is not visible to another session.

Settings are parsed in milliseconds when they carry no unit, and with the server's units otherwise.

### Pools

`connection_cause_pools(idle_over interval DEFAULT '10 minutes')` returns one row per role, database
and application: sessions, active, idle, idle in transaction, how many have been idle for at least
`idle_over`, and the longest idle time. A finding is printed when no session is working and some are
idle over the threshold, or when at least half are. The rows are `derived` from one snapshot: a pool
that is busy at its peak can look idle now, and a pooler can hold idle server sessions on purpose.
Idle ages use `clock_timestamp()`, not `now()`, so a caller inside a long transaction does not see a
negative idle time.

### Churn

`connection_cause_churn()` reads the PostgreSQL 14 session counters in `pg_stat_database`, one row per
database: sessions, abandoned (the client went away without closing the session), fatal and killed,
session time and idle-in-transaction time, since `stats_reset`, with hourly rates of abandoned and
killed when the reset time is known. The rows are `measured`. Caveats: killed includes every
`pg_terminate_backend` and session timeout, including commands this tool printed; idle-in-transaction
time grows only at a state change; the server does not record which client went away.

## Certainty and not established

Every row has a certainty: `measured`, `derived` or `not established`.

- `measured`: the client sessions and their attributes are visible.
- `derived`: the cap, ages and grouping come from the measured rows.
- `not established`: the tool cannot see enough to support the claim.

**Not established, and said so in the output:**

- **Pooler queueing.** A pooler can queue clients outside the server, so the server count can be low
  while clients are waiting. The tool sees the server, not the pooler.
- **Client-side leaks.** It sees sessions, not why an application opens more than it needs.
- **Operating-system file-descriptor limits.** It cannot read the host limit or the process table.
- **A hidden session's role, database, application and state.** Without `pg_read_all_stats`, another
  role's row can be visible with those fields null. The tool reports a `not established` group with a
  separate `unattributed_rows` count and names the grant that would fill it. It never reports zero
  hidden sessions. A partially visible client backend with missing attributes is counted in the same
  row rather than dropped.
- **A count that disagrees with `pg_stat_database.numbackends`.** It reports the disagreement rather
  than choosing one number.
- **A role or database cap consumed by sessions outside the group.** The cap is context, not a
  per-group headroom.
- **Whether a session is about to commit or has uncommitted work.** `idle in transaction` proves there
  is a transaction, not what it will do next.

The session count is not the same as the connection limit. A quiet server with a pooler queue is not
established by this tool.

## Act

`connection_cause_command(pid, min_idle interval DEFAULT '5 minutes',
min_idle_in_transaction interval DEFAULT '1 minute')` returns one printed command for one session,
with its cost and what the client loses. It never runs the command.

| State | Command | Cost and what the client loses |
|---|---|---|
| `active` | `SELECT pg_cancel_backend(<pid>);` | cancels the current statement; the transaction may remain open; the client sees a cancellation error |
| `idle`, aged at least `min_idle` | `SELECT pg_terminate_backend(<pid>);` | closes the session; no open transaction is lost; the client must reconnect |
| `idle in transaction`, aged at least `min_idle_in_transaction` | `SELECT pg_terminate_backend(<pid>);` | rolls back the open transaction; uncommitted work is lost; locks and the snapshot are released |
| too young, self, missing pid, or no privilege | no command, with the reason | nothing is run |

It never returns `pg_terminate_backend` for an active session, at any age. The function refuses to
build a command for the reading session, for a pid that is gone, or for a session the caller cannot
signal. It does not take a group or a predicate, so there is no mass kill. An operator who wants to
act on several sessions must choose each pid and paste each command.

### Timeout preview (added 2026-12-29)

`connection_cause_timeout_preview(idle_session_timeout, idle_in_transaction_timeout)` answers "if I
set the idle timeout to this value, whom would it reach?" without setting anything. For each idle
group of `connection_cause()` it gives the current timeout and its source, how many sessions have
already been idle at least the proposed value (from `state_change`), the oldest idle time, and whether
a server-wide value reaches the group: only when the group's timeout comes from the server; a role,
database or role-in-database setting wins over it. A NULL or non-positive value previews nothing for
that state.

Measured on PostgreSQL 14 and 19 (`ALTER SYSTEM` then `pg_reload_conf()`): sessions that were
already idle, or idle in a transaction, before the reload were still there eight seconds after a
three-second timeout took effect, while sessions that went idle after the reload were ended. The
timer is armed when a session goes idle, so the preview's count is "would have been ended had the
value been in force", and every row says that a changed value ends a session only after its next
command. Ending a session now is `connection_cause_command(pid)`, one pid at a time.

The printed command needs `pg_signal_backend`, or a superuser. The reader does not need that role; it
only prints text. That separation is deliberate: seeing the inventory is not the same as being
allowed to terminate a session.

## v0.1 scope: Diagnose and Act

v0.1 has no sampler, no history table, no prune and no alert. Detect and Review are deferred to v0.2.

The question is about the current holders. A history would answer a different question, such as which
application held slots at 03:00 or how a peak compared with yesterday. That is useful, but it is not
required to answer "who is using all the connections now?" `pg_limit_runway` already owns the
connection limit, the headroom and the alert. A second sampler here would add a history of role,
database and application names for a question v0.1 does not ask.

That history would be more sensitive than a numeric query history. It would name tenants,
applications, databases and working hours, and could reveal when a role or application was active.
A v0.1 history would therefore force a privacy and retention decision before the core question has
been proved.

v0.1 stores no userid, no role name, no database name, no application name and no session row. It
writes nothing. The negative contract check is therefore the v0.1 contract in stage 1: no `NOTIFY`,
no `LISTEN`, no claimed channel, no history table and no alert table.

If v0.2 adds Review, it must decide:

- whether to store role and database names or OIDs; an OID is not anonymization because it resolves
  to the same name;
- a retention maximum, the scheduled prune and who runs it; the extension does not prune by itself;
- that the history tables are closed to `PUBLIC`, with a grant test;
- that deleted rows remain in backups, WAL and replicas after the prune;
- never to store query text, parameter values, client addresses or credentials.

Detect waits for that decision too. A connection alert that names an application is useful, but it
belongs after the privacy and retention choice, not before it.

## Grants

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `pg_read_all_stats` | monitoring role | attribute other roles' sessions | role, database, application and state are hidden for other roles; those rows are `not established` |
| `connection_cause()`, `connection_cause_text()`, `connection_cause_sessions()` | `EXECUTE` to the monitoring role | the reader interface | refused |
| `connection_cause_pools(interval)`, `connection_cause_churn()` | `EXECUTE` to the monitoring role | the pool and churn readers | refused |
| `connection_cause_limits()`, `connection_cause_blockers()`, `connection_cause_vacuum_holders()` | `EXECUTE` to the monitoring role, plus `EXECUTE` on the sibling's documented function | the sibling readers | refused; without the sibling grant the reader says `not established` |
| `connection_cause_command(pid, interval, interval)` | `EXECUTE` to the monitoring role | prints the release command | refused |
| `pg_signal_backend` | the operator who pastes the command, not the extension | allows cancel or terminate | the printed command is refused by the server |

All functions are `SECURITY INVOKER`, not `SECURITY DEFINER`, and run with the caller's rights. The
reports write nothing and the tool never runs a command. `EXECUTE` is revoked from `PUBLIC`.

`pg_read_all_settings` is not needed: the connection settings are readable as values. The source file
and line are not part of this question.

## Optional siblings

Implemented on 2026-12-28. The basic holder rows are complete without any sibling.

All objects are prefixed `connection_cause_*`. There is no custom setting; if one is added it is
`connection_cause.<setting>`.

Detection is through `pg_extension` by `extname`. The namespace comes from
`pg_extension.extnamespace` joined to `pg_namespace`; the version comes from
`pg_extension.extversion` and is compared as numeric components, not as a raw string. A version with
any suffix is `not supported`, because a release candidate of the minimum version is older than the
minimum version. The documented function is called read-only with its documented signature and the
caller's rights, through `to_regprocedure` and `has_function_privilege` first. No sibling table is
read, no sibling setting is changed and no `SECURITY DEFINER` assumption is made. An error inside the
sibling call becomes `not established` with the error text, never a failed report.

Each reader has the same four states:

- `not installed`: the sibling is absent from `pg_extension`.
- `not supported`: it is present but older than the minimum, or a prerelease.
- `not established`: the function is missing, the caller has no `EXECUTE` on it, or it failed.
- a value, including zero: a measured sibling value. Zero is never used for absent or unknown.

The sibling data is in separate readers rather than extra columns on `connection_cause()`. That keeps
the basic rows, their order, certainty and commands identical with and without the siblings (a test
compares them), and it keeps `connection_cause()` a plain SQL function that needs no grant on any
sibling.

| Reader | Sibling and minimum | Reads | Returns |
|---|---|---|---|
| `connection_cause_limits()` | `pg_limit_runway` 0.7.0 | `limit_runway_findings(0, '30 days')`, `kind = 'connections'` only | object, value and its basis (`peak` when the sibling's state is `peak`, else `current`), limit, headroom (limit minus that value), used fraction, until date, state, source |
| `connection_cause_blockers()` | `pg_lock_tree` 1.5.3 | `lock_tree_roots()`, identity, age and count columns only, never `query` | root pid, role, database, application, state, transaction and state age, blocked sessions, longest wait, whether the root holds a connection (`root_pid = 0` is a prepared transaction) |
| `connection_cause_vacuum_holders()` | `pg_bloat_cause` 0.7.0 | `bloat_cause_holder('0', 1000)`, `kind = 'session'` only | the pids holding back vacuum |

`connection_cause_command()` reads `pg_lock_tree` the same way for every client pid it would act on:
when `lock_tree_roots()` names that pid as a root (`root_pid` joined to the pid; `root_pid = 0` is a
prepared transaction and never matches), the detail adds how many sessions queue behind it and the
longest wait. 1.5.3 is the minimum because before it a waiter behind a waiter behind a prepared
transaction could be reported as a root of its own.

`connection_cause_command()` reads `pg_bloat_cause` the same way for an idle-in-transaction pid at or
over its threshold: when the sibling names that pid as a horizon holder, the detail adds that ending
the session also lets vacuum clean up. Without the sibling the row is unchanged.

The suite runs every reader with the sibling absent, older than the minimum, a release candidate of
the minimum (pg_limit_runway), at a supported version, and without the sibling grant, using test-only
fixtures in `test/fixtures`. A family run with the real siblings skips the fixture cases.

## The fixture

One scratch PostgreSQL instance per major, 14 to 19.0, created for the run with a
unique name and a label and removed by exact name. No shared host cluster, no prune and no host
address is used.

Cases:

- a clean server with only the test session, which must produce no holder group;
- several `idle` sessions under different roles, databases and applications;
- an `idle in transaction` session holding a snapshot;
- an `active` session, which must get a cancel command and never a terminate command;
- a per-role `rolconnlimit`, with a role at its own limit;
- a per-database `datconnlimit`, with a database at its limit;
- `superuser_reserved_connections` on every major, and `reserved_connections` on 16 and later;
- empty and duplicate `application_name` values;
- the same inventory with and without `pg_read_all_stats`: the hidden rows must be `not established`,
  not zero and not attributed to a made-up role;
- a `pg_stat_database.numbackends` mismatch, which must be reported rather than reconciled;
- a younger-than-threshold idle session, which must get no command;
- an active session, a self pid, a missing pid and a caller without `pg_signal_backend`;
- an older `pg_limit_runway` and no `pg_limit_runway` for the sibling states;
- an upgrade check and a clean uninstall check in stage 4.

Each case asserts the ranking, the state order, the certainty, the cap context and the Act cost, not
only that a row exists.

## The one risk

**Terminating a session about to commit.** An `active` session can be in the middle of a transaction
that is about to commit, and `pg_terminate_backend` would roll it back. The mitigation is absolute:
active sessions get `pg_cancel_backend`, never terminate; terminate is only for aged `idle` and
`idle in transaction` sessions; the thresholds are arguments; the command is printed and never run;
there is no group command and no mass kill.

## Out of scope

Pooler internals and queueing; mass termination; operating-system file-descriptor and process limits;
query text, parameter values and client addresses; query tuning; connection-pooling configuration;
the connection limit, headroom, projected date and alert owned by `pg_limit_runway`; history, sampler,
prune and alerting in v0.1; credentials and authentication policy; cross-cluster fan-out; and any
automatic action. The tool names the holders and prints one command for a human to choose.

## Stages

v0.1

1. Skeleton: control file, 0.1.0, install and uninstall scripts, grants matrix, lint, `pgxn.toml`, CI
   on 14 to 19.0, and the negative contract check: no `NOTIFY`, no channel, no
   history table, no alert table.
2. Diagnose: `connection_cause()`, `connection_cause_text()`, `connection_cause_sessions()`, the
   grouping, ranking, certainty, cap context and not-established cases; scenarios and a defects suite.
3. Act: `connection_cause_command()`, the cancel and terminate paths, the age thresholds, the cost and
   what the client loses. Printed, never run.
4. Benchmark script with the stated fixture and a self-check; upgrade check; uninstall check.
5. Release context (waits, release timeout), pools, churn and the three optional sibling readers;
   recorded defects; tag v0.1.0.

v0.2

6. Detect and Review, only after the privacy and retention decision above. Recorded 2026-12-29 at
   the first-release review: a 7-day history of who held the slots (counts per role, database,
   application and state; no query text, no addresses; closed to PUBLIC), so "who held the slots at
   03:10?" can be answered after the incident, with alerts that link to pg_limit_runway's peaks.
   About 2 days; it needs the privacy decision first.
7. Slots used by replication and background workers, read from pg_lag_cause where it is installed.
   About half a day.

## 0.2.0: Detect and Review (built 2026-12-31)

The privacy and retention decision above, as taken for 0.2.0 (the first-release review's plan,
agreed by the maintainer with the feature on 2026-12-31):

- role, database and application are stored as names; an OID would resolve to the same name;
- counts per state and the oldest ages only: no pid, query text, parameter, client address, host or
  credential;
- the snapshot, history and alert tables are closed to PUBLIC, with a grant test;
- retention 7 days by default through `connection_cause_prune()`, which the operator schedules; the
  extension prunes nothing by itself; deleted rows remain in backups, WAL and replicas.

Review is `connection_cause_at(moment, max_gap)` and `connection_cause_trend(window)`. Detect is one
alert, `holder piling up`, per holder (role, database, application, all states together), on share
rungs of the server limit: 25 percent with at least 5 sessions, then 50, 75, 90; clear under 12.5
percent. It does not repeat `pg_limit_runway`'s limit, headroom or projected date. Rules and payloads
are in `docs/alerting.md`. Item 7 (slots used by replication and background workers) is not in 0.2.0.

**The Act permission fix.** 0.1.0 printed a command only for a superuser or a member of
`pg_signal_backend`. The server's rule (signalfuncs.c, `pg_signal_backend()`, read on the 14 to 19
branches) is: a superuser's session, or one with no role, only a superuser may signal; any other
session the current role may signal when it has the privileges of the session's role or of
`pg_signal_backend`, both checked with `has_privs_of_role`. PostgreSQL 18 adds
`pg_signal_autovacuum_worker`, which does not concern client sessions. 0.2.0 checks exactly that,
with `pg_has_role(..., 'USAGE')`, and `test/04_command.sql` has the server confirm both answers.

## What was checked while writing this

The `pg_stat_activity` visibility rule was spot-checked on PostgreSQL 18: without
`pg_read_all_stats`, another role's session appears with null role, database, application and state,
not as an absent row. The `reserved_connections` split was checked on 14 and 16, and
`pg_stat_database.numbackends` exists on both. The `pg_limit_runway` connection finding and
`limit_runway_findings()` signature were checked in its released 0.7.0 SQL.

Stage 2 ran the Diagnose fixture on PostgreSQL 14 to 19. Ranking, the Diagnose cases and the Act
thresholds are covered by `test/01_connection_cause.sql`, `test/03_limits.sql` and `test/04_command.sql`.
