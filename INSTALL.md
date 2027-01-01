# Installing pg_connection_cause

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** On 13 and earlier `CREATE EXTENSION` refuses and says why. |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Reads | `pg_stat_activity`, `pg_database`, `pg_roles`, `pg_stat_database`, `pg_db_role_setting`, `pg_settings` and `pg_extension`; the connection settings through `current_setting()`. |

## Install

```bash
git clone <this repository>
cd pg_connection_cause
sudo make install
```

```sql
CREATE EXTENSION pg_connection_cause;
```

The extension files must be on the server. Managed services that do not allow this are not promised.

## Alternative script pair

After `make install`, the same extension can be created or removed with:

```bash
psql -f scripts/sql/install.sql
psql -f scripts/sql/uninstall.sql
```

This is a convenience pair, not a managed-service script route. The generated route with no
`CREATE EXTENSION` is not offered.

## Grants matrix

**0.2.0 adds Detect and Review.** The matrix below is the installed grant shape.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `pg_read_all_stats` | monitoring role | attribute other roles' sessions | role, database, application and state are hidden for other roles: `connection_cause()` counts them in one `not established` row, and `connection_cause_sessions()` returns no pids for them but adds one `not established` row (NULL pid) saying how many are hidden |
| `connection_cause()` | `EXECUTE` to the monitoring role | the ranked holder groups | refused |
| `connection_cause_text()` | `EXECUTE` to the monitoring role | the same answer as text | refused |
| `connection_cause_sessions()` | `EXECUTE` to the monitoring role | the pids in one group | refused |
| `connection_cause_pools(interval)` | `EXECUTE` to the monitoring role | working against idle sessions per application | refused |
| `connection_cause_timeout_preview(interval, interval)` | `EXECUTE` to the monitoring role | what a proposed idle timeout would reach; nothing is set | refused |
| `connection_cause_churn()` | `EXECUTE` to the monitoring role | session-end counters per database | refused |
| `connection_cause_limits()` | `EXECUTE` to the monitoring role, and `EXECUTE` on `limit_runway_findings()` | the headroom from `pg_limit_runway` | refused; without the sibling grant the reader says not established |
| `connection_cause_blockers()` | `EXECUTE` to the monitoring role, and `EXECUTE` on `lock_tree_roots()` | the root blockers from `pg_lock_tree` | refused; without the sibling grant the reader says not established |
| `connection_cause_vacuum_holders()` | `EXECUTE` to the monitoring role, and `EXECUTE` on `bloat_cause_holder()` | the vacuum holders from `pg_bloat_cause` | refused; without the sibling grant the reader says not established |
| `connection_cause_command()` | `EXECUTE` to the monitoring role | prints the release command | refused |
| `pg_signal_backend` | the operator who pastes a command for another role's session | allows cancel or terminate of any non-superuser session | the server allows only the caller's own sessions and those of roles it inherits; `connection_cause_command()` gives no command for the rest and says why |
| `connection_cause_sample(timestamptz)` | `EXECUTE` to the sampling role, with `pg_read_all_stats` | writes one sample | refused; without `pg_read_all_stats` the sample records the hidden rows as a gap |
| `connection_cause_snapshot`, `connection_cause_history` | `SELECT, INSERT` to the sampling role; `SELECT` to readers; `DELETE` to the pruning role | the history | refused |
| `connection_cause_prune(interval)` | `EXECUTE` and `DELETE` on both history tables to the pruning role | retention | history grows |
| `connection_cause_at(timestamptz, interval)`, `connection_cause_trend(interval)` | `EXECUTE` and `SELECT` on both history tables to readers | Review | refused |
| `connection_cause_notify()`, `connection_cause_notify_resolved()`, `connection_cause_rung(bigint, integer)` | `EXECUTE` to the alerting role, with `SELECT` on both history tables and `SELECT, INSERT, UPDATE, DELETE` on `connection_cause_alert` | Detect | refused |

The functions run with the caller's rights, never `SECURITY DEFINER`, and `EXECUTE` is revoked from
`PUBLIC`. The three tables are closed to `PUBLIC`: they name roles, databases and applications, the state of their sessions (which the server
otherwise shows only to `pg_read_all_stats`) and when they were connected, so grant `SELECT` only to the
roles that may see that.

## Uninstall

```sql
DROP EXTENSION pg_connection_cause;
```

The history and alert tables are dropped with the extension. `make check-uninstall` proves a clean drop.

## What it never does

It never runs `pg_cancel_backend` or `pg_terminate_backend`; it only prints a command for a human to
choose. It never reads query text, parameter values or client addresses. The Act command never takes
a group or a predicate, so there is no mass kill. The optional siblings are read through their
documented functions only, never their tables, and nothing of theirs is changed.
