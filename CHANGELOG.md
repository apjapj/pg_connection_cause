# pg_connection_cause changes

## 0.1.0 - 2026-12-29

The first public release.

- `connection_cause()`, `connection_cause_text()` and `connection_cause_sessions()`
  (which adds one `not established` row counting the sessions the caller cannot attribute),
  ranked by slots held and then state, age, role, database and application.
- `connection_cause_command(pid, min_idle, min_idle_in_transaction)` prints one `pg_cancel_backend` or `pg_terminate_backend` command for one session, with its age, cost and what the client loses. It never runs the command, never takes a group or predicate, and never returns terminate for an active session.
- Release context in `connection_cause()`: how many active sessions in each group wait on a lock or
  another event, and the timeout that would release the group, with its source (role in database,
  role, database, server, or not established when the reading role's own override hides it).
- `connection_cause_pools(idle_over)`: working against idle sessions per role, database and
  application, and how many have been idle for at least `idle_over`.
- `connection_cause_timeout_preview(idle, idle_in_transaction)`: per idle group, how many sessions
  have been idle at least that long, and whether a server-wide value reaches the group (a role or
  database setting wins). Nothing is set. It says that a changed value ends a session only after its
  next command: a reload does not end a session that is already idle (measured on 14 and 19).
- `connection_cause_churn()`: abandoned, fatal and killed sessions per database since the statistics
  were reset, with hourly rates.
- Optional siblings, read through their documented functions with the caller's rights:
  `connection_cause_limits()` (headroom from `pg_limit_runway` 0.7.0+, with `value_basis` marking a
  sampled peak from 0.8.0), `connection_cause_blockers()`
  (root blockers from `pg_lock_tree` 1.5.3+, never their query text; the Act
  command names a session that is a root blocker) and
  `connection_cause_vacuum_holders()` (vacuum holders from `pg_bloat_cause` 0.7.0+). The Act command
  says when an idle transaction it would end also holds back vacuum. A release candidate of a minimum
  version is not supported.
- Release checks: the read-overhead benchmark with its dblink fixture and self-check, the no-older-version upgrade check, and the clean uninstall check.
- No history or alert table yet.

Security contact: security@slonik.vip.
