-- pg_connection_cause 0.2.0: Diagnose, Act, Detect and Review.
--
-- connection_cause_command() prints one release command for one session. It never runs it, never
-- takes a group or predicate, and never reads query text, parameter values or client addresses.
--
-- 0.2.0 adds a sampled history of who held the client slots (role, database and application names
-- with counts per state; no pid, query text or address), a reader for any past moment, a trend per
-- holder, and family alerts on the connection_cause channel when one holder piles up. The objects are
-- at the end of this file.
--
-- Three siblings are optional and read only through their documented functions, with the caller's
-- rights: pg_limit_runway (connection headroom), pg_lock_tree (the root blocker of lock waiters) and
-- pg_bloat_cause (idle transactions that also hold back vacuum). The basic rows are identical with
-- and without them; each sibling reader says "not installed", "not supported" or "not established"
-- rather than a value it could not read.

\echo Use "CREATE EXTENSION pg_connection_cause" to load this file. \quit

CREATE FUNCTION @extschema@.connection_cause()
RETURNS TABLE (
  rank             int,
  role_name        name,
  database_name    name,
  application_name text,
  state            text,
  connections      bigint,
  unattributed_rows bigint,
  oldest_age       interval,
  oldest_xact_age  interval,
  oldest_pid       int,
  server_limit     int,
  role_limit       int,
  database_limit   int,
  lock_waiting     bigint,
  other_waiting    bigint,
  release_timeout  interval,
  release_timeout_setting text,
  release_timeout_source  text,
  certainty        text,
  unknowns         text[]
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH settings AS (
  SELECT current_setting('max_connections')::int AS max_connections,
         current_setting('superuser_reserved_connections')::int AS superuser_reserved,
         current_setting('reserved_connections', true) IS NOT NULL AS reserved_present,
         coalesce(nullif(current_setting('reserved_connections', true), '')::int, 0) AS reserved
),
caps AS (
  SELECT max_connections - superuser_reserved - reserved AS server_limit,
         reserved_present
    FROM settings
),
databases AS (
  SELECT datname, datconnlimit FROM pg_catalog.pg_database
),
roles AS (
  SELECT rolname, rolconnlimit, rolsuper FROM pg_catalog.pg_roles
),
all_activity AS (
  SELECT a.pid, a.usename, a.datname, a.application_name, a.state,
         a.backend_start, a.xact_start, a.backend_type, a.wait_event_type
    FROM pg_catalog.pg_stat_activity a
),
activity AS (
  SELECT * FROM all_activity WHERE pid <> pg_catalog.pg_backend_pid()
),
visible AS (
  SELECT a.pid, a.usename, a.datname, a.application_name, a.state,
         a.backend_start, a.xact_start, a.wait_event_type
    FROM activity a
   WHERE a.backend_type = 'client backend'
     AND a.usename IS NOT NULL
     AND a.datname IS NOT NULL
     AND a.state IS NOT NULL
),
grouped AS (
  SELECT a.usename AS role_name,
         a.datname AS database_name,
         coalesce(nullif(a.application_name, ''), 'no application_name') AS application_name,
         a.state,
         count(*)::bigint AS connections,
         now() - min(a.backend_start) AS oldest_age,
         CASE WHEN a.state LIKE 'idle in transaction%'
              THEN now() - min(coalesce(a.xact_start, a.backend_start))
         END AS oldest_xact_age,
         (array_agg(a.pid ORDER BY a.backend_start))[1] AS oldest_pid,
         min(a.backend_start) AS oldest_started,
         count(*) FILTER (WHERE a.state = 'active' AND a.wait_event_type = 'Lock')::bigint AS lock_waiting,
         count(*) FILTER (WHERE a.state = 'active' AND a.wait_event_type IS NOT NULL
                                AND a.wait_event_type <> 'Lock')::bigint AS other_waiting,
         CASE a.state
           WHEN 'idle' THEN 1
           WHEN 'idle in transaction' THEN 2
           WHEN 'idle in transaction (aborted)' THEN 3
           WHEN 'active' THEN 4
           WHEN 'fastpath function call' THEN 5
           WHEN 'disabled' THEN 6
           ELSE 7
         END AS state_rank
    FROM visible a
   GROUP BY a.usename, a.datname,
             coalesce(nullif(a.application_name, ''), 'no application_name'),
             a.state
),
ranked AS (
  SELECT (row_number() OVER (
             ORDER BY connections DESC, state_rank, oldest_started ASC,
                      role_name, database_name, application_name
           ))::int AS rank,
         role_name, database_name, application_name, state, connections,
         oldest_age, oldest_xact_age, oldest_pid,
         state_rank, oldest_started, lock_waiting, other_waiting,
         CASE WHEN state = 'idle' THEN 'idle_session_timeout'
              WHEN state LIKE 'idle in transaction%' THEN 'idle_in_transaction_session_timeout'
              WHEN state IN ('active', 'fastpath function call') THEN 'statement_timeout'
         END AS timeout_setting
    FROM grouped
),
-- The timeout that would release each group, as the server applies it at login: a setting for the
-- role in the database wins, then the role in every database, then the database for every role,
-- then the server value. The server value is read from this session's reset value; when this
-- session's own role or database carries an override of that setting, the server value underneath
-- is hidden from SQL and is not established.
overrides AS (
  SELECT s.setrole, s.setdatabase,
         split_part(c.cfg, '=', 1) AS name,
         substr(c.cfg, length(split_part(c.cfg, '=', 1)) + 2) AS value
    FROM pg_catalog.pg_db_role_setting s
   CROSS JOIN LATERAL unnest(s.setconfig) AS c(cfg)
   WHERE split_part(c.cfg, '=', 1) IN ('idle_session_timeout', 'idle_in_transaction_session_timeout',
                                       'statement_timeout')
),
server_timeouts AS (
  SELECT st.name, st.reset_val,
         EXISTS (
           SELECT 1 FROM overrides o
            WHERE o.name = st.name
              AND ((o.setrole = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = session_user)
                    AND o.setdatabase IN (0, (SELECT oid FROM pg_catalog.pg_database
                                               WHERE datname = current_database())))
                   OR (o.setrole = 0
                       AND o.setdatabase = (SELECT oid FROM pg_catalog.pg_database
                                             WHERE datname = current_database())))
         ) AS hidden
    FROM pg_catalog.pg_settings st
   WHERE st.name IN ('idle_session_timeout', 'idle_in_transaction_session_timeout', 'statement_timeout')
),
timeouts AS (
  SELECT r.rank,
         CASE WHEN rd.value IS NOT NULL THEN 'role in database'
              WHEN ro.value IS NOT NULL THEN 'role'
              WHEN db.value IS NOT NULL THEN 'database'
              WHEN sv.hidden THEN 'not established'
              WHEN sv.name IS NOT NULL THEN 'server'
         END AS source,
         CASE WHEN rd.value IS NOT NULL OR ro.value IS NOT NULL OR db.value IS NOT NULL
              THEN coalesce(rd.value, ro.value, db.value)
              WHEN NOT sv.hidden THEN sv.reset_val
         END AS timeout_value
    FROM ranked r
    LEFT JOIN pg_catalog.pg_roles rr ON rr.rolname = r.role_name
    LEFT JOIN pg_catalog.pg_database dd ON dd.datname = r.database_name
    LEFT JOIN overrides rd ON rd.name = r.timeout_setting AND rd.setrole = rr.oid AND rd.setdatabase = dd.oid
    LEFT JOIN overrides ro ON ro.name = r.timeout_setting AND ro.setrole = rr.oid AND ro.setdatabase = 0
    LEFT JOIN overrides db ON db.name = r.timeout_setting AND db.setrole = 0 AND db.setdatabase = dd.oid
    LEFT JOIN server_timeouts sv ON sv.name = r.timeout_setting
),
unattributed AS (
  SELECT h.hidden_rows + p.partial_client_rows AS row_count,
         h.hidden_rows,
         p.partial_client_rows
    FROM (SELECT count(*)::bigint AS hidden_rows
            FROM activity
           WHERE backend_type IS NULL) h
   CROSS JOIN (SELECT count(*)::bigint AS partial_client_rows
                 FROM activity
                WHERE backend_type = 'client backend'
                  AND (usename IS NULL OR datname IS NULL OR state IS NULL)) p
),
crosscheck AS (
  SELECT (SELECT coalesce(sum(numbackends), 0)
            FROM pg_catalog.pg_stat_database)::bigint AS stat_db_total,
         (SELECT count(*)
            FROM all_activity
           WHERE datname IS NOT NULL)::bigint AS activity_total
)
SELECT r.rank, r.role_name, r.database_name, r.application_name, r.state,
       r.connections, NULL::bigint, r.oldest_age, r.oldest_xact_age, r.oldest_pid,
       c.server_limit,
       CASE WHEN ro.rolconnlimit = -1 THEN NULL ELSE ro.rolconnlimit END,
       CASE WHEN d.datconnlimit = -1 THEN NULL ELSE d.datconnlimit END,
       r.lock_waiting, r.other_waiting,
       CASE WHEN btrim(t.timeout_value) ~ '^[0-9]+$'
                   THEN nullif(make_interval(secs => btrim(t.timeout_value)::numeric / 1000), interval '0')
                 WHEN btrim(t.timeout_value) ~ '^[0-9]+(\.[0-9]+)?\s*(us|ms|s|min|h|d)$'
                   THEN nullif(btrim(t.timeout_value)::interval, interval '0')
            END,
       r.timeout_setting,
       t.source,
       'derived'::text,
       array_remove(ARRAY[
         CASE WHEN NOT c.reserved_present
              THEN 'reserved_connections does not exist on this server; server_limit is max_connections - superuser_reserved_connections.'::text
         END,
         'the caps are context, not a per-group headroom; sessions outside the group can consume a role or database cap.'::text,
         'clients queued outside the server in a pooler are not visible.'::text,
         'why an application opens more sessions than it needs is not visible.'::text,
         'operating-system file-descriptor limits are not read.'::text,
         CASE WHEN r.state LIKE 'idle in transaction%'
              THEN 'whether the session holds uncommitted work or will commit is not established.'::text
         END,
         CASE WHEN ro.rolsuper
              THEN 'the role is a superuser; role and database limits do not apply.'::text
         END,
         CASE WHEN r.timeout_setting IS NOT NULL
              THEN format('a client can set its own %s in its session; that value is not visible.', r.timeout_setting)
         END,
         CASE WHEN t.source = 'not established'
              THEN format('the server value of %s is hidden by an override on the reading role or database; read it as another role.', r.timeout_setting)
         END,
         CASE WHEN r.lock_waiting > 0
              THEN format('%s of these sessions wait on a heavyweight lock; connection_cause_blockers() names the blocker when pg_lock_tree is installed.', r.lock_waiting)
         END
       ], NULL::text)
  FROM ranked r
  LEFT JOIN timeouts t ON t.rank = r.rank
 CROSS JOIN caps c
  LEFT JOIN roles ro ON ro.rolname = r.role_name
  LEFT JOIN databases d ON d.datname = r.database_name
UNION ALL
SELECT NULL::int, NULL::name, NULL::name, NULL::text, 'not established'::text,
       NULL::bigint, u.row_count, NULL::interval, NULL::interval, NULL::int,
       NULL::int, NULL::int, NULL::int,
       NULL::bigint, NULL::bigint, NULL::interval, NULL::text, NULL::text,
       'not established'::text,
       ARRAY[format('%s pg_stat_activity rows cannot be classified as client sessions: %s hidden rows and %s client backends with missing attributes. The hidden rows include background processes and are not a client connection count; grant pg_read_all_stats to fill the hidden attributes.', u.row_count, u.hidden_rows, u.partial_client_rows)]
  FROM unattributed u
 WHERE u.row_count > 0
UNION ALL
SELECT NULL::int, NULL::name, NULL::name, NULL::text, 'not established'::text,
       NULL::bigint, NULL::bigint, NULL::interval, NULL::interval, NULL::int,
       NULL::int, NULL::int, NULL::int,
       NULL::bigint, NULL::bigint, NULL::interval, NULL::text, NULL::text,
       'not established'::text,
       ARRAY[format('pg_stat_database.numbackends totals %s but pg_stat_activity shows %s database-bound backends; the difference is not established', cc.stat_db_total, cc.activity_total)]
  FROM crosscheck cc
 WHERE NOT EXISTS (SELECT 1 FROM unattributed u WHERE u.row_count > 0)
   AND cc.stat_db_total IS DISTINCT FROM cc.activity_total
 ORDER BY 1 NULLS LAST, 2 NULLS LAST, 3 NULLS LAST, 4 NULLS LAST, 5;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause() IS
  'Who holds the client connection slots: one derived row per role, database, application and state, '
  'ranked by slots held, then state, age, role, database and application. Read-only.';

CREATE FUNCTION @extschema@.connection_cause_text()
RETURNS SETOF text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT CASE
         WHEN c.rank IS NULL THEN
           format('not established: %s', array_to_string(c.unknowns, ' '))
         ELSE
           format('%s. %s connection%s: role %s, database %s, application %s, state %s, oldest session %s%s; caps: ordinary server %s, role %s, database %s%s%s; certainty %s%s',
                  c.rank,
                  c.connections,
                  CASE WHEN c.connections = 1 THEN '' ELSE 's' END,
                  c.role_name,
                  c.database_name,
                  c.application_name,
                  c.state,
                  c.oldest_age,
                  CASE WHEN c.oldest_xact_age IS NULL THEN ''
                       ELSE format(', oldest transaction %s', c.oldest_xact_age)
                  END,
                  c.server_limit,
                  coalesce(c.role_limit::text, 'none'),
                  coalesce(c.database_limit::text, 'none'),
                  CASE WHEN c.state = 'active' AND (c.lock_waiting > 0 OR c.other_waiting > 0)
                       THEN format('; waiting: %s on a lock, %s on another event', c.lock_waiting, c.other_waiting)
                       ELSE ''
                  END,
                  CASE WHEN c.release_timeout_setting IS NULL THEN ''
                       WHEN c.release_timeout_source = 'not established'
                         THEN format('; %s not established', c.release_timeout_setting)
                       WHEN c.release_timeout IS NULL
                         THEN format('; no %s applies (%s), so the server never %s',
                                     c.release_timeout_setting, c.release_timeout_source,
                                     CASE WHEN c.state = 'active' THEN 'cancels these statements'
                                          ELSE 'closes these sessions' END)
                       ELSE format('; %s %s (%s)', c.release_timeout_setting, c.release_timeout,
                                   c.release_timeout_source)
                  END,
                  c.certainty,
                  CASE WHEN cardinality(c.unknowns) = 0 THEN ''
                       ELSE format('; caveats: %s', array_to_string(c.unknowns, ' '))
                  END)
       END
  FROM @extschema@.connection_cause() c
 ORDER BY c.rank NULLS LAST, c.role_name NULLS LAST, c.database_name NULLS LAST,
          c.application_name NULLS LAST, c.state;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_text() IS
  'The holder groups as one sentence per row, with certainty and caveats. Read-only.';

CREATE FUNCTION @extschema@.connection_cause_sessions(
  p_role        name,
  p_database    name,
  p_application text,
  p_state       text
)
RETURNS TABLE (
  pid              int,
  role_name        name,
  database_name    name,
  application_name text,
  state            text,
  backend_age      interval,
  xact_age         interval,
  certainty        text,
  detail           text
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH activity AS (
  SELECT a.pid, a.usename, a.datname, a.application_name, a.state,
         a.backend_start, a.xact_start, a.backend_type
    FROM pg_catalog.pg_stat_activity a
   WHERE a.pid <> pg_catalog.pg_backend_pid()
),
visible AS (
  SELECT a.pid,
         a.usename,
         a.datname,
         coalesce(nullif(a.application_name, ''), 'no application_name') AS application_name,
         a.state,
         now() - a.backend_start AS backend_age,
         CASE WHEN a.xact_start IS NULL THEN NULL ELSE now() - a.xact_start END AS xact_age,
         a.backend_start
    FROM activity a
   WHERE p_role IS NOT NULL
     AND p_database IS NOT NULL
     AND p_application IS NOT NULL
     AND p_state IS NOT NULL
     AND p_state <> 'not established'
     AND a.backend_type = 'client backend'
     AND a.usename IS NOT NULL
     AND a.datname IS NOT NULL
     AND a.state IS NOT NULL
     AND a.usename = p_role
     AND a.datname = p_database
     AND coalesce(nullif(a.application_name, ''), 'no application_name') = p_application
     AND a.state = p_state
),
-- Rows this role cannot attribute: without pg_read_all_stats another role's session shows with its
-- type, role, database or state hidden. Any of them may belong to the group asked for, so an empty or
-- short answer is never left to read as "no other sessions": one not-established row says how many.
hidden AS (
  SELECT count(*)::bigint AS n
    FROM activity a
   WHERE a.backend_type IS NULL
      OR (a.backend_type = 'client backend'
          AND (a.usename IS NULL OR a.datname IS NULL OR a.state IS NULL))
)
SELECT r.pid, r.usename, r.datname, r.application_name, r.state, r.backend_age, r.xact_age,
       r.certainty, r.detail
  FROM (
    SELECT 0 AS ord, v.backend_start, v.pid, v.usename, v.datname, v.application_name, v.state,
           v.backend_age, v.xact_age, 'measured'::text AS certainty, NULL::text AS detail
      FROM visible v
    UNION ALL
    SELECT 1, NULL::timestamptz, NULL::int, NULL::name, NULL::name, NULL::text, 'not established'::text,
           NULL::interval, NULL::interval, 'not established'::text,
           format('%s pg_stat_activity rows are hidden from this role and may belong to this group; they include background processes; grant pg_read_all_stats to see them', h.n)
      FROM hidden h
     WHERE h.n > 0
  ) r
 ORDER BY r.ord, r.backend_start NULLS LAST, r.pid;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_sessions(name, name, text, text) IS
  'The individual pids in one visible client holder group; a not-established group returns no pids. '
  'When this role cannot attribute some sessions, one not-established row with a NULL pid says how many '
  'are hidden, so a short answer is not read as complete. Read-only. The Act command is separate.';

CREATE FUNCTION @extschema@.connection_cause_pools(p_idle_over interval DEFAULT '10 minutes')
RETURNS TABLE (
  rank                 int,
  role_name            name,
  database_name        name,
  application_name     text,
  sessions             bigint,
  active               bigint,
  idle                 bigint,
  idle_in_transaction  bigint,
  idle_over            bigint,
  longest_idle         interval,
  finding              text,
  certainty            text,
  unknowns             text[]
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH visible AS (
  SELECT a.usename, a.datname,
         coalesce(nullif(a.application_name, ''), 'no application_name') AS application_name,
         a.state, a.state_change, a.backend_start
    FROM pg_catalog.pg_stat_activity a
   WHERE a.pid <> pg_catalog.pg_backend_pid()
     AND a.backend_type = 'client backend'
     AND a.usename IS NOT NULL
     AND a.datname IS NOT NULL
     AND a.state IS NOT NULL
),
-- Idle ages use clock_timestamp(), not now(): a caller inside a long transaction would otherwise
-- see every session that went idle after its transaction began as idle for a negative time.
pools AS (
  SELECT usename AS role_name, datname AS database_name, application_name,
         count(*)::bigint AS sessions,
         count(*) FILTER (WHERE state = 'active')::bigint AS active,
         count(*) FILTER (WHERE state = 'idle')::bigint AS idle,
         count(*) FILTER (WHERE state LIKE 'idle in transaction%')::bigint AS idle_in_transaction,
         count(*) FILTER (WHERE state = 'idle'
                            AND clock_timestamp() - coalesce(state_change, backend_start)
                                >= coalesce(p_idle_over, interval '0'))::bigint AS idle_over,
         max(clock_timestamp() - coalesce(state_change, backend_start)) FILTER (WHERE state = 'idle') AS longest_idle
    FROM visible
   GROUP BY usename, datname, application_name
)
SELECT (row_number() OVER (ORDER BY p.idle_over DESC, p.sessions DESC, p.role_name,
                                    p.database_name, p.application_name))::int,
       p.role_name, p.database_name, p.application_name,
       p.sessions, p.active, p.idle, p.idle_in_transaction, p.idle_over, p.longest_idle,
       CASE WHEN p.idle_over > 0 AND p.active = 0 AND p.idle_in_transaction = 0
              THEN format('no session is working; %s of %s have been idle for at least %s',
                          p.idle_over, p.sessions, coalesce(p_idle_over, interval '0'))
            WHEN p.idle_over * 2 >= p.sessions AND p.idle_over > 0
              THEN format('%s of %s sessions have been idle for at least %s; %s working now',
                          p.idle_over, p.sessions, coalesce(p_idle_over, interval '0'), p.active)
       END,
       'derived'::text,
       ARRAY[
         'one snapshot: a pool that is busy at its peak can look idle now.'::text,
         'a pooler in front of the server can hold these sessions on purpose; its own queue is not visible.'::text
       ]
  FROM pools p
 ORDER BY 1;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_pools(interval) IS
  'Per role, database and application: how many sessions are working against how many sit idle, '
  'and how many have been idle for at least p_idle_over. Points at pools larger than their work, '
  'or leaking. Derived from one snapshot. Read-only.';

CREATE FUNCTION @extschema@.connection_cause_churn()
RETURNS TABLE (
  database_name             name,
  sessions                  bigint,
  sessions_abandoned        bigint,
  sessions_fatal            bigint,
  sessions_killed           bigint,
  session_time              interval,
  idle_in_transaction_time  interval,
  counted_since             timestamptz,
  abandoned_per_hour        numeric,
  killed_per_hour           numeric,
  finding                   text,
  certainty                 text,
  unknowns                  text[]
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT d.datname,
       d.sessions, d.sessions_abandoned, d.sessions_fatal, d.sessions_killed,
       make_interval(secs => d.session_time / 1000),
       make_interval(secs => d.idle_in_transaction_time / 1000),
       d.stats_reset,
       CASE WHEN d.stats_reset IS NOT NULL AND now() > d.stats_reset
            THEN round(d.sessions_abandoned / (extract(epoch FROM now() - d.stats_reset) / 3600), 2)
       END,
       CASE WHEN d.stats_reset IS NOT NULL AND now() > d.stats_reset
            THEN round(d.sessions_killed / (extract(epoch FROM now() - d.stats_reset) / 3600), 2)
       END,
       concat_ws('; ',
         CASE WHEN d.sessions_abandoned > 0
              THEN format('%s sessions ended because the client went away without closing them', d.sessions_abandoned)
         END,
         CASE WHEN d.sessions_fatal > 0
              THEN format('%s sessions ended on a fatal error', d.sessions_fatal)
         END,
         CASE WHEN d.sessions_killed > 0
              THEN format('%s sessions were terminated by an operator or a timeout', d.sessions_killed)
         END),
       'measured'::text,
       array_remove(ARRAY[
         CASE WHEN d.stats_reset IS NULL
              THEN 'the counters have not been reset on this server, so the period they cover is not established and no rate is given.'::text
         END,
         'killed counts every pg_terminate_backend and session timeout, including commands this tool printed and someone ran.'::text,
         'idle_in_transaction_time grows only when a session changes state, so a transaction that is still open is not in it yet.'::text,
         'which client or application went away is not recorded by the server.'::text
       ], NULL::text)
  FROM pg_catalog.pg_stat_database d
 WHERE d.datname IS NOT NULL
 ORDER BY d.sessions_abandoned DESC, d.sessions_killed DESC, d.sessions_fatal DESC, d.datname;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_churn() IS
  'Per database, the session-end counters since the statistics were last reset: abandoned by the '
  'client, ended by a fatal error, killed by an operator or a timeout. Measured. Read-only.';

CREATE FUNCTION @extschema@.connection_cause_limits()
RETURNS TABLE (
  object          text,
  current_value   numeric,
  value_basis     text,
  limit_value     numeric,
  headroom        numeric,
  used_fraction   numeric,
  until_date      timestamptz,
  limit_state     text,
  limit_source    text,
  certainty       text,
  detail          text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_version text;
  v_schema  name;
  v_state   text;
  v_detail  text;
  fn        regprocedure;
BEGIN
  SELECT e.extversion, n.nspname INTO v_version, v_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_limit_runway';
  IF NOT FOUND THEN
    v_state := 'not installed';
    v_detail := 'pg_limit_runway is not installed; the basic report is complete without it';
  ELSIF v_version !~ '^[0-9]+(\.[0-9]+)*$'
        OR (CASE WHEN v_version ~ '^[0-9]+(\.[0-9]+)*$' THEN string_to_array(v_version, '.')::int[] END) < ARRAY[0, 7, 0] THEN
    -- Compared as numeric components. A version with any suffix (a release candidate) is not
    -- supported: a candidate of the minimum version is older than the minimum version.
    v_state := 'not supported';
    v_detail := format('pg_limit_runway %s is installed; this reader needs 0.7.0 or later', v_version);
  ELSE
    v_state := 'installed';
  END IF;
  IF v_state <> 'installed' THEN
    RETURN QUERY SELECT NULL::text, NULL::numeric, NULL::text, NULL::numeric, NULL::numeric, NULL::numeric,
                        NULL::timestamptz, v_state, NULL::text, v_state, v_detail;
    RETURN;
  END IF;

  fn := to_regprocedure(format('%I.limit_runway_findings(numeric, interval)', v_schema));
  IF fn IS NULL THEN
    RETURN QUERY SELECT NULL::text, NULL::numeric, NULL::text, NULL::numeric, NULL::numeric, NULL::numeric,
                        NULL::timestamptz, 'not established'::text, NULL::text, 'not established'::text,
                        format('pg_limit_runway %s has no limit_runway_findings(numeric, interval)', v_version);
    RETURN;
  END IF;
  IF NOT has_function_privilege(fn, 'EXECUTE') THEN
    RETURN QUERY SELECT NULL::text, NULL::numeric, NULL::text, NULL::numeric, NULL::numeric, NULL::numeric,
                        NULL::timestamptz, 'not established'::text, NULL::text, 'not established'::text,
                        'the caller has no EXECUTE on limit_runway_findings(numeric, interval)'::text;
    RETURN;
  END IF;

  BEGIN
    RETURN QUERY EXECUTE format(
      'SELECT f.object, f.current_value,
              CASE WHEN f.current_value IS NULL THEN NULL::text
                   WHEN f.state = ''peak'' THEN ''peak''::text
                   ELSE ''current''::text END,
              f.limit_value,
              CASE WHEN f.current_value IS NOT NULL AND f.limit_value IS NOT NULL
                   THEN f.limit_value - f.current_value END,
              f.used_fraction, f.until_date,
              CASE WHEN f.state = ''not established'' THEN ''not established''::text ELSE f.state END,
              $1,
              CASE WHEN f.state = ''not established'' THEN ''not established''::text ELSE ''measured''::text END,
              CASE WHEN f.state = ''peak''
                   THEN f.detail || ''; the value is the sampled peak, not the count now, and the headroom is at that peak''
                   ELSE f.detail END
         FROM %I.limit_runway_findings(0::numeric, interval ''30 days'') f
        WHERE f.kind = ''connections''
        ORDER BY f.rank_class, f.object', v_schema)
      USING format('pg_limit_runway %s', v_version);
  EXCEPTION WHEN others THEN
    RETURN QUERY SELECT NULL::text, NULL::numeric, NULL::text, NULL::numeric, NULL::numeric, NULL::numeric,
                        NULL::timestamptz, 'not established'::text, NULL::text, 'not established'::text,
                        format('limit_runway_findings() failed: %s', SQLERRM);
  END;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_limits() IS
  'The connection headroom from the optional sibling pg_limit_runway (0.7.0 or later): one row per '
  'connection limit it reports, or one row saying not installed, not supported or not established. '
  'Read-only; the basic report does not depend on it.';

CREATE FUNCTION @extschema@.connection_cause_blockers()
RETURNS TABLE (
  root_pid          int,
  role_name         text,
  database_name     text,
  application_name  text,
  state             text,
  xact_age          interval,
  state_age         interval,
  blocked_sessions  bigint,
  longest_wait      interval,
  holds_connection  boolean,
  blocker_source    text,
  certainty         text,
  detail            text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_version text;
  v_schema  name;
  v_state   text;
  v_detail  text;
  fn        regprocedure;
BEGIN
  SELECT e.extversion, n.nspname INTO v_version, v_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_lock_tree';
  IF NOT FOUND THEN
    v_state := 'not installed';
    v_detail := 'pg_lock_tree is not installed; the basic report is complete without it';
  ELSIF v_version !~ '^[0-9]+(\.[0-9]+)*$'
        OR (CASE WHEN v_version ~ '^[0-9]+(\.[0-9]+)*$' THEN string_to_array(v_version, '.')::int[] END) < ARRAY[1, 5, 3] THEN
    -- Compared as numeric components. A version with any suffix (a release candidate) is not
    -- supported: a candidate of the minimum version is older than the minimum version.
    v_state := 'not supported';
    -- 1.5.3: before it, a waiter behind a waiter behind a prepared transaction could be a root of its own.
    v_detail := format('pg_lock_tree %s is installed; this reader needs 1.5.3 or later', v_version);
  ELSE
    v_state := 'installed';
  END IF;
  IF v_state <> 'installed' THEN
    RETURN QUERY SELECT NULL::int, NULL::text, NULL::text, NULL::text, v_state,
                        NULL::interval, NULL::interval, NULL::bigint, NULL::interval,
                        NULL::boolean, NULL::text, v_state, v_detail;
    RETURN;
  END IF;

  fn := to_regprocedure(format('%I.lock_tree_roots()', v_schema));
  IF fn IS NULL OR NOT has_function_privilege(fn, 'EXECUTE') THEN
    RETURN QUERY SELECT NULL::int, NULL::text, NULL::text, NULL::text, 'not established'::text,
                        NULL::interval, NULL::interval, NULL::bigint, NULL::interval,
                        NULL::boolean, NULL::text, 'not established'::text,
                        CASE WHEN fn IS NULL THEN format('pg_lock_tree %s has no lock_tree_roots()', v_version)
                             ELSE 'the caller has no EXECUTE on lock_tree_roots()' END;
    RETURN;
  END IF;

  -- Only the identity, age and count columns are read: never the query text the sibling also returns.
  BEGIN
    RETURN QUERY EXECUTE format(
      'SELECT r.root_pid, r.usename::text, r.datname::text,
              coalesce(nullif(r.application_name, ''''), ''no application_name''),
              r.state, r.xact_age, r.state_age, r.blocked_sessions, r.longest_wait,
              r.root_pid <> 0,
              $1, ''measured''::text,
              CASE WHEN r.root_pid = 0
                   THEN format(''a prepared transaction blocks %%s session%%s; it holds no connection, see pg_prepared_xacts'',
                               r.blocked_sessions, CASE WHEN r.blocked_sessions = 1 THEN '''' ELSE ''s'' END)
                   ELSE format(''pid %%s blocks %%s session%%s'', r.root_pid, r.blocked_sessions,
                               CASE WHEN r.blocked_sessions = 1 THEN '''' ELSE ''s'' END)
              END
         FROM %I.lock_tree_roots() r
        ORDER BY r.blocked_sessions DESC, r.root_pid', v_schema)
      USING format('pg_lock_tree %s', v_version);
  EXCEPTION WHEN others THEN
    RETURN QUERY SELECT NULL::int, NULL::text, NULL::text, NULL::text, 'not established'::text,
                        NULL::interval, NULL::interval, NULL::bigint, NULL::interval,
                        NULL::boolean, NULL::text, 'not established'::text,
                        format('lock_tree_roots() failed: %s', SQLERRM);
  END;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_blockers() IS
  'The root blockers of lock waiters, from the optional sibling pg_lock_tree (1.5.3 or later): who '
  'holds the lock that the waiting sessions queue behind. No rows when nothing waits; one row saying '
  'not installed, not supported or not established otherwise. Never reads query text. Read-only.';

CREATE FUNCTION @extschema@.connection_cause_vacuum_holders()
RETURNS TABLE (
  sibling_state text,
  pid           int,
  detail        text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_version text;
  v_schema  name;
  v_state   text;
  v_detail  text;
  fn        regprocedure;
BEGIN
  SELECT e.extversion, n.nspname INTO v_version, v_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_bloat_cause';
  IF NOT FOUND THEN
    v_state := 'not installed';
    v_detail := 'pg_bloat_cause is not installed; the basic report is complete without it';
  ELSIF v_version !~ '^[0-9]+(\.[0-9]+)*$'
        OR (CASE WHEN v_version ~ '^[0-9]+(\.[0-9]+)*$' THEN string_to_array(v_version, '.')::int[] END) < ARRAY[0, 7, 0] THEN
    -- Compared as numeric components. A version with any suffix (a release candidate) is not
    -- supported: a candidate of the minimum version is older than the minimum version.
    v_state := 'not supported';
    v_detail := format('pg_bloat_cause %s is installed; this reader needs 0.7.0 or later', v_version);
  ELSE
    v_state := 'installed';
  END IF;
  IF v_state <> 'installed' THEN
    RETURN QUERY SELECT v_state, NULL::int, v_detail;
    RETURN;
  END IF;

  fn := to_regprocedure(format('%I.bloat_cause_holder(interval, bigint)', v_schema));
  IF fn IS NULL OR NOT has_function_privilege(fn, 'EXECUTE') THEN
    RETURN QUERY SELECT 'not established'::text, NULL::int,
                        CASE WHEN fn IS NULL THEN format('pg_bloat_cause %s has no bloat_cause_holder(interval, bigint)', v_version)
                             ELSE 'the caller has no EXECUTE on bloat_cause_holder(interval, bigint)' END;
    RETURN;
  END IF;

  BEGIN
    RETURN QUERY EXECUTE format(
      'SELECT ''measured''::text, h.pid, format(''pg_bloat_cause %%s names pid %%s as holding back vacuum'', $1, h.pid)
         FROM %I.bloat_cause_holder(interval ''0'', 1000::bigint) h
        WHERE h.kind = ''session'' AND h.pid IS NOT NULL', v_schema)
      USING v_version;
    IF NOT FOUND THEN
      RETURN QUERY SELECT 'measured'::text, NULL::int,
                          format('pg_bloat_cause %s names no session as holding back vacuum', v_version);
    END IF;
  EXCEPTION WHEN others THEN
    RETURN QUERY SELECT 'not established'::text, NULL::int,
                        format('bloat_cause_holder() failed: %s', SQLERRM);
  END;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_vacuum_holders() IS
  'The client sessions that the optional sibling pg_bloat_cause (0.7.0 or later) names as holding '
  'back vacuum; a row with a NULL pid carries not installed, not supported, not established or none. '
  'Read-only.';

CREATE FUNCTION @extschema@.connection_cause_command(
  p_pid integer,
  p_min_idle interval DEFAULT '5 minutes',
  p_min_idle_in_transaction interval DEFAULT '1 minute'
)
RETURNS TABLE (
  pid        integer,
  action     text,
  command    text,
  state      text,
  age        interval,
  age_basis  text,
  cost       text,
  loses      text,
  certainty  text,
  detail     text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  a             record;
  is_super      boolean;
  target_super  boolean;
  can_signal    boolean;
  v_age         interval;
  v_basis       text;
  v_version     text;
  v_schema      name;
  v_holder      boolean;
  v_vacuum      text := '';
  v_blocked     bigint;
  v_wait        interval;
  v_blocks      text := '';
BEGIN
  IF p_pid IS NULL THEN
    RETURN QUERY SELECT NULL::integer, 'none'::text, NULL::text, NULL::text,
                        NULL::interval, NULL::text, 'nothing is run'::text,
                        'no client change'::text, 'not established'::text,
                        'no pid was given'::text;
    RETURN;
  END IF;

  SELECT s.pid, s.usesysid, s.usename, s.datname, s.application_name, s.state,
         s.backend_type, s.backend_start, s.xact_start, s.state_change
    INTO a
    FROM pg_catalog.pg_stat_activity s
   WHERE s.pid = p_pid;

  IF NOT FOUND THEN
    RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, NULL::text,
                        NULL::interval, NULL::text, 'nothing is run'::text,
                        'no client change'::text, 'not established'::text,
                        format('pid %s is not present in pg_stat_activity', p_pid);
    RETURN;
  END IF;

  IF p_pid = pg_catalog.pg_backend_pid() THEN
    RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                        NULL::interval, NULL::text, 'nothing is run'::text,
                        'no client change'::text, 'measured'::text,
                        'the reading session cannot signal itself'::text;
    RETURN;
  END IF;

  IF a.backend_type IS DISTINCT FROM 'client backend' OR a.state IS NULL THEN
    RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                        NULL::interval, NULL::text, 'nothing is run'::text,
                        'no client change'::text, 'not established'::text,
                        format('pid %s is not a visible client session', p_pid);
    RETURN;
  END IF;

  -- The server's own rule for pg_cancel_backend and pg_terminate_backend, the same on PostgreSQL 14
  -- to 19 for a client backend: a session of a superuser (or of no role) only a superuser may signal;
  -- any other session the current role may signal when it has the privileges of the session's role
  -- (its own sessions, or a role it inherits) or of pg_signal_backend. Both are checked with
  -- privileges (USAGE), not bare membership, as the server checks them. 0.1.0 required
  -- pg_signal_backend even for the caller's own sessions.
  SELECT r.rolsuper INTO target_super
    FROM pg_catalog.pg_roles r
   WHERE r.oid = a.usesysid;

  SELECT r.rolsuper INTO is_super
    FROM pg_catalog.pg_roles r
   WHERE r.rolname = current_user;
  is_super := coalesce(is_super, false);
  IF target_super IS NULL OR target_super THEN
    can_signal := is_super;
  ELSE
    can_signal := is_super
                  OR pg_catalog.pg_has_role(current_user, a.usesysid, 'USAGE')
                  OR pg_catalog.pg_has_role(current_user, 'pg_signal_backend', 'USAGE');
  END IF;

  IF NOT can_signal THEN
    RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                        NULL::interval, NULL::text, 'nothing is run'::text,
                        'no client change'::text, 'derived'::text,
                        CASE WHEN target_super IS NULL OR target_super
                             THEN format('the caller cannot signal pid %s: it is a superuser''s session, and only a superuser may signal it', p_pid)
                             ELSE format('the caller cannot signal pid %s: it needs the privileges of role %s (its own sessions, or a role it inherits) or of pg_signal_backend', p_pid, a.usename)
                        END;
    RETURN;
  END IF;

  -- Optional sibling: when pg_lock_tree 1.5.3 or later names this pid as a root blocker, every
  -- detail below says how many sessions queue behind it. Without it, or when it cannot be read, the
  -- row is unchanged. root_pid 0 (a prepared transaction) never matches a connection.
  SELECT e.extversion, n.nspname INTO v_version, v_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_lock_tree';
  IF FOUND AND v_version ~ '^[0-9]+(\.[0-9]+)*$'
     AND (CASE WHEN v_version ~ '^[0-9]+(\.[0-9]+)*$' THEN string_to_array(v_version, '.')::int[] END) >= ARRAY[1, 5, 3]
     AND to_regprocedure(format('%I.lock_tree_roots()', v_schema)) IS NOT NULL
     AND has_function_privilege(to_regprocedure(format('%I.lock_tree_roots()', v_schema)), 'EXECUTE') THEN
    BEGIN
      EXECUTE format('SELECT r.blocked_sessions, r.longest_wait FROM %I.lock_tree_roots() r
                       WHERE r.root_pid = $1 AND r.root_pid <> 0', v_schema)
        INTO v_blocked, v_wait USING p_pid;
      IF v_blocked IS NOT NULL THEN
        v_blocks := format('; pg_lock_tree %s names this session as a root blocker: %s session%s queued behind it, longest wait %s',
                           v_version, v_blocked, CASE WHEN v_blocked = 1 THEN '' ELSE 's' END,
                           coalesce(v_wait::text, 'not established'));
      END IF;
    EXCEPTION WHEN others THEN
      v_blocks := '';
    END;
  END IF;

  IF a.state = 'active' THEN
    RETURN QUERY SELECT p_pid, 'cancel'::text,
                        format('SELECT pg_cancel_backend(%s);', p_pid),
                        a.state, clock_timestamp() - a.state_change, 'state'::text,
                        'cancels the current statement; the transaction may remain open'::text,
                        'the client sees a cancellation error'::text,
                        'measured'::text,
                        'the pid is active; cancel is the least destructive command, and terminate is never returned for an active session'::text || v_blocks;
    RETURN;
  END IF;

  IF a.state = 'idle' THEN
    v_age := clock_timestamp() - coalesce(a.state_change, a.backend_start);
    v_basis := 'state';
    IF v_age < coalesce(p_min_idle, interval '0') THEN
      RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                          v_age, v_basis, 'nothing is run'::text,
                          'no client change'::text, 'measured'::text,
                          format('the session has been idle for %s, below the %s threshold%s',
                                 v_age, coalesce(p_min_idle, interval '0'), v_blocks);
      RETURN;
    END IF;
    RETURN QUERY SELECT p_pid, 'terminate'::text,
                        format('SELECT pg_terminate_backend(%s);', p_pid),
                        a.state, v_age, v_basis,
                        'closes the session; no open transaction is lost'::text,
                        'the client must reconnect'::text,
                        'measured'::text,
                        format('the session has been idle for %s, at or above the %s threshold%s',
                               v_age, coalesce(p_min_idle, interval '0'), v_blocks);
    RETURN;
  END IF;

  IF a.state LIKE 'idle in transaction%' THEN
    v_age := clock_timestamp() - coalesce(a.xact_start, a.state_change, a.backend_start);
    v_basis := 'transaction';
    -- Optional sibling: when pg_bloat_cause 0.7.0 or later names this pid as holding back vacuum,
    -- the detail says so. Without it, or when it cannot be read, the row is unchanged.
    SELECT e.extversion, n.nspname INTO v_version, v_schema
      FROM pg_catalog.pg_extension e
      JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'pg_bloat_cause';
    IF FOUND AND v_version ~ '^[0-9]+(\.[0-9]+)*$'
       AND (CASE WHEN v_version ~ '^[0-9]+(\.[0-9]+)*$' THEN string_to_array(v_version, '.')::int[] END) >= ARRAY[0, 7, 0]
       AND to_regprocedure(format('%I.bloat_cause_holder(interval, bigint)', v_schema)) IS NOT NULL
       AND has_function_privilege(to_regprocedure(format('%I.bloat_cause_holder(interval, bigint)', v_schema)), 'EXECUTE') THEN
      BEGIN
        EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I.bloat_cause_holder(interval ''0'', 1000::bigint) h
                                        WHERE h.kind = ''session'' AND h.pid = $1)', v_schema)
          INTO v_holder USING p_pid;
        IF v_holder THEN
          v_vacuum := format('; pg_bloat_cause %s names this session as holding back vacuum, so ending it also lets vacuum clean up', v_version);
        END IF;
      EXCEPTION WHEN others THEN
        v_vacuum := '';
      END;
    END IF;
    IF v_age < coalesce(p_min_idle_in_transaction, interval '0') THEN
      RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                          v_age, v_basis, 'nothing is run'::text,
                          'no client change'::text, 'measured'::text,
                          format('the transaction has been open for %s, below the %s threshold%s',
                                 v_age, coalesce(p_min_idle_in_transaction, interval '0'), v_blocks);
      RETURN;
    END IF;
    RETURN QUERY SELECT p_pid, 'terminate'::text,
                        format('SELECT pg_terminate_backend(%s);', p_pid),
                        a.state, v_age, v_basis,
                        'rolls back the open transaction and releases its locks and snapshot'::text,
                        'uncommitted work is lost; the client must reconnect'::text,
                        'measured'::text,
                        format('the transaction has been open for %s, at or above the %s threshold%s%s',
                               v_age, coalesce(p_min_idle_in_transaction, interval '0'), v_blocks, v_vacuum);
    RETURN;
  END IF;

  RETURN QUERY SELECT p_pid, 'none'::text, NULL::text, a.state,
                      NULL::interval, NULL::text, 'nothing is run'::text,
                      'no client change'::text, 'not established'::text,
                      format('state %s is not an actionable release state', a.state);
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_command(integer, interval, interval) IS
  'One printed release command for one session, with its cost and what the client loses. It never '
  'runs the command, never takes a group or predicate, and never returns terminate for an active '
  'session. Read-only.';

-- Timeout preview: if the idle timeouts were set to these values, which idle groups would they
-- reach, and how many of their sessions have already been idle that long? Nothing is set and nothing
-- is run. A server-wide value reaches only the groups whose timeout comes from the server; a role,
-- database or role-in-database setting wins over it. Measured on PostgreSQL 14 and 19: a reload
-- does not end a session that is already idle. The timer is armed when a session goes idle, so a
-- new value ends a session only after its next command, once it has been idle that long again.
CREATE FUNCTION @extschema@.connection_cause_timeout_preview(
  p_idle_session_timeout interval DEFAULT NULL,
  p_idle_in_transaction_timeout interval DEFAULT NULL
)
RETURNS TABLE (
  role_name          name,
  database_name      name,
  application_name   text,
  state              text,
  connections        bigint,
  timeout_setting    text,
  current_timeout    interval,
  current_source     text,
  proposed_timeout   interval,
  idle_at_least      bigint,
  oldest_idle        interval,
  server_value_applies text,
  certainty          text,
  detail             text
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH proposed AS (
  SELECT 'idle_session_timeout'::text AS timeout_setting, p_idle_session_timeout AS value
  UNION ALL
  SELECT 'idle_in_transaction_session_timeout', p_idle_in_transaction_timeout
),
groups AS (
  SELECT g.role_name, g.database_name, g.application_name, g.state, g.connections,
         g.release_timeout, g.release_timeout_setting, g.release_timeout_source
    FROM @extschema@.connection_cause() g
   WHERE g.rank IS NOT NULL
     AND g.release_timeout_setting IN ('idle_session_timeout', 'idle_in_transaction_session_timeout')
),
sessions AS (
  SELECT a.usename AS role_name, a.datname AS database_name,
         coalesce(nullif(a.application_name, ''), 'no application_name') AS application_name,
         -- clock_timestamp(), not now(): a preview run inside a long transaction still measures today.
         a.state, pg_catalog.clock_timestamp() - a.state_change AS idle_for
    FROM pg_catalog.pg_stat_activity a
   WHERE a.pid <> pg_catalog.pg_backend_pid()
     AND a.backend_type = 'client backend'
     AND a.usename IS NOT NULL AND a.datname IS NOT NULL AND a.state IS NOT NULL
     AND a.state LIKE 'idle%'
),
hidden AS (
  SELECT count(*)::bigint AS n
    FROM pg_catalog.pg_stat_activity a
   WHERE a.pid <> pg_catalog.pg_backend_pid()
     AND (a.backend_type IS NULL
          OR (a.backend_type = 'client backend' AND (a.usename IS NULL OR a.datname IS NULL OR a.state IS NULL)))
)
SELECT g.role_name, g.database_name, g.application_name, g.state, g.connections,
       g.release_timeout_setting, g.release_timeout, g.release_timeout_source,
       pr.value,
       (SELECT count(*) FROM sessions s
         WHERE s.role_name = g.role_name AND s.database_name = g.database_name
           AND s.application_name = g.application_name AND s.state = g.state
           AND s.idle_for >= pr.value)::bigint,
       (SELECT max(s.idle_for) FROM sessions s
         WHERE s.role_name = g.role_name AND s.database_name = g.database_name
           AND s.application_name = g.application_name AND s.state = g.state),
       CASE g.release_timeout_source
         WHEN 'server' THEN 'yes'
         WHEN 'not established' THEN 'not established'
         ELSE format('no: the %s setting wins over a server value', g.release_timeout_source)
       END,
       CASE WHEN g.release_timeout_source = 'not established' THEN 'not established' ELSE 'derived' END,
       concat_ws(' ',
         format('%s of %s session%s in this group %s been idle%s for at least %s.',
                (SELECT count(*) FROM sessions s
                  WHERE s.role_name = g.role_name AND s.database_name = g.database_name
                    AND s.application_name = g.application_name AND s.state = g.state
                    AND s.idle_for >= pr.value),
                g.connections, CASE WHEN g.connections = 1 THEN '' ELSE 's' END,
                CASE WHEN g.connections = 1 THEN 'has' ELSE 'have' END,
                CASE WHEN g.state LIKE 'idle in transaction%' THEN ' in an open transaction' ELSE '' END,
                pr.value),
         CASE g.release_timeout_source
           WHEN 'server' THEN format('A server-wide %s reaches this group.', g.release_timeout_setting)
           WHEN 'not established' THEN format('Whether a server-wide %s reaches this group is not established: an override on the reading role or database hides the server value.', g.release_timeout_setting)
           ELSE format('A server-wide %s does not reach this group: its %s setting wins; set it there instead (ALTER ROLE or ALTER DATABASE ... SET, for new sessions).', g.release_timeout_setting, g.release_timeout_source)
         END,
         'A changed value does not end a session that is already idle: it ends a session only after its next command, once it has been idle that long again. connection_cause_command(pid) prints the release for one session now.',
         CASE WHEN g.state LIKE 'idle in transaction%'
              THEN 'Ending such a session rolls back its open transaction.'
              ELSE 'The client loses its connection and must reconnect.'
         END,
         'A client can set its own value in its session; that value is not visible.')
  FROM groups g
  JOIN proposed pr ON pr.timeout_setting = g.release_timeout_setting
 WHERE pr.value > interval '0'
UNION ALL
SELECT NULL::name, NULL::name, NULL::text, 'not established'::text, NULL::bigint,
       NULL::text, NULL::interval, NULL::text, NULL::interval, NULL::bigint, NULL::interval,
       NULL::text, 'not established'::text,
       format('%s pg_stat_activity rows are hidden from this role and are not previewed; they include background processes; grant pg_read_all_stats to see the sessions of other roles.', h.n)
  FROM hidden h
 WHERE h.n > 0
   AND (coalesce(p_idle_session_timeout, interval '0') > interval '0'
        OR coalesce(p_idle_in_transaction_timeout, interval '0') > interval '0')
 ORDER BY 1 NULLS LAST, 2 NULLS LAST, 3 NULLS LAST, 4;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_timeout_preview(interval, interval) IS
  'If idle_session_timeout or idle_in_transaction_session_timeout were set to these values: per idle '
  'group, how many sessions have been idle that long, and whether a server-wide value reaches the group. '
  'Nothing is set or run; a changed value ends a session only after its next command. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_text() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_sessions(name, name, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_command(integer, interval, interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_pools(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_churn() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_limits() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_blockers() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_vacuum_holders() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_timeout_preview(interval, interval) FROM PUBLIC;

-- Detect and Review (0.2.0): a sampled history of who held the client slots, a reader for any past
-- moment, a trend per holder, and family alerts on the connection_cause channel.
--
-- The privacy decision recorded in docs/design.md for v0.2: the history stores role, database and
-- application names with session counts per state and the oldest ages. It stores no pid, no query
-- text, no parameter, no client address, no host and no credential. The tables are closed to PUBLIC.
-- The default retention is 7 days and nothing prunes by itself: the operator schedules
-- connection_cause_prune(). Deleted rows remain in backups, WAL and replicas after a prune.
--
-- pg_limit_runway owns the connection limit, its headroom, the sampled peak and the projected date.
-- None of that is repeated here: these alerts are about one holder's share of the slots, not about
-- the server running out.

CREATE TABLE @extschema@.connection_cause_snapshot (
    sampled_at          timestamptz PRIMARY KEY,
    max_connections     integer NOT NULL,
    superuser_reserved  integer NOT NULL,
    reserved            integer NOT NULL,
    server_limit        integer NOT NULL,
    client_sessions     bigint NOT NULL,
    unattributed_rows   bigint NOT NULL,
    gaps                text[] NOT NULL DEFAULT '{}'
);

COMMENT ON TABLE @extschema@.connection_cause_snapshot IS
  'One row per connection_cause_sample() call: the connection caps, the client sessions the sampler '
  'could attribute, and the pg_stat_activity rows it could not. gaps names a reading the sample could '
  'not make; an alert that needs it is neither cleared from it.';

CREATE TABLE @extschema@.connection_cause_history (
    sampled_at        timestamptz NOT NULL
                      REFERENCES @extschema@.connection_cause_snapshot(sampled_at) ON DELETE CASCADE,
    role_name         text NOT NULL,
    database_name     text NOT NULL,
    application_name  text NOT NULL,
    state             text NOT NULL,
    connections       bigint NOT NULL,
    oldest_age        interval,
    oldest_xact_age   interval,
    PRIMARY KEY (sampled_at, role_name, database_name, application_name, state)
);

COMMENT ON TABLE @extschema@.connection_cause_history IS
  'The client sessions at each sample, counted per role, database, application and state, with the '
  'oldest session age and, for idle in transaction, the oldest transaction age. No pid, query text, '
  'client address or credential is stored.';

REVOKE ALL ON TABLE @extschema@.connection_cause_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.connection_cause_history FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('@extschema@.connection_cause_snapshot', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.connection_cause_history', '');

-- The only writer of the history. The grouping is connection_cause()'s: client backends with a
-- visible role, database and state, the reading session left out, an empty application_name shown
-- as 'no application_name'.
CREATE FUNCTION @extschema@.connection_cause_sample(
    p_sampled_at timestamptz DEFAULT NULL
)
RETURNS TABLE (
    sampled_at        timestamptz,
    groups            integer,
    client_sessions   bigint,
    unattributed_rows bigint,
    gaps              text[]
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_at       timestamptz;
    v_max      integer := current_setting('max_connections')::integer;
    v_super    integer := current_setting('superuser_reserved_connections')::integer;
    v_reserved integer := coalesce(nullif(current_setting('reserved_connections', true), '')::integer, 0);
    v_groups   integer;
    v_sessions bigint;
    v_hidden   bigint;
    v_gaps     text[] := '{}';
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'connection_cause_sample: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction',
                DETAIL = 'A standby cannot write the history.',
                HINT = 'Read connection_cause() on the standby; sample on the primary.';
    END IF;

    v_at := coalesce(p_sampled_at, now());
    IF EXISTS (SELECT 1 FROM @extschema@.connection_cause_snapshot s WHERE s.sampled_at = v_at) THEN
        RAISE EXCEPTION 'connection_cause_sample: a sample already exists at %', v_at
          USING ERRCODE = 'unique_violation';
    END IF;

    -- pg_stat_activity is read from one snapshot for the whole transaction, so the count and the
    -- groups below see the same sessions.
    SELECT count(*) FILTER (WHERE r.backend_type IS NULL
                               OR (r.backend_type = 'client backend'
                                   AND (r.usename IS NULL OR r.datname IS NULL OR r.state IS NULL)))
      INTO v_hidden
      FROM pg_catalog.pg_stat_activity r
     WHERE r.pid <> pg_catalog.pg_backend_pid();
    IF v_hidden > 0 THEN
        v_gaps := v_gaps || format('%s pg_stat_activity rows could not be attributed; without pg_read_all_stats another role''s sessions are hidden, so a standing alert is not cleared from this sample', v_hidden);
    END IF;

    -- The snapshot row goes first: every history row refers to it.
    SELECT count(*)::bigint INTO v_sessions
      FROM pg_catalog.pg_stat_activity r
     WHERE r.pid <> pg_catalog.pg_backend_pid()
       AND r.backend_type = 'client backend'
       AND r.usename IS NOT NULL AND r.datname IS NOT NULL AND r.state IS NOT NULL;

    INSERT INTO @extschema@.connection_cause_snapshot (
        sampled_at, max_connections, superuser_reserved, reserved, server_limit, client_sessions,
        unattributed_rows, gaps)
    VALUES (v_at, v_max, v_super, v_reserved, v_max - v_super - v_reserved, v_sessions, v_hidden, v_gaps);

    INSERT INTO @extschema@.connection_cause_history (
        sampled_at, role_name, database_name, application_name, state, connections, oldest_age,
        oldest_xact_age)
    SELECT v_at, r.usename::text, r.datname::text,
           coalesce(nullif(r.application_name, ''), 'no application_name'), r.state,
           count(*)::bigint, v_at - min(r.backend_start),
           CASE WHEN r.state LIKE 'idle in transaction%'
                THEN v_at - min(coalesce(r.xact_start, r.backend_start)) END
      FROM pg_catalog.pg_stat_activity r
     WHERE r.pid <> pg_catalog.pg_backend_pid()
       AND r.backend_type = 'client backend'
       AND r.usename IS NOT NULL AND r.datname IS NOT NULL AND r.state IS NOT NULL
     GROUP BY r.usename, r.datname, coalesce(nullif(r.application_name, ''), 'no application_name'), r.state;
    GET DIAGNOSTICS v_groups = ROW_COUNT;

    RETURN QUERY SELECT v_at, v_groups, v_sessions, v_hidden, v_gaps;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_sample(timestamptz) IS
  'Record one sample on the primary: client sessions per role, database, application and state, the '
  'caps, and the rows that could not be attributed. The only writer of the history. Refused on a '
  'standby. No pid, query text or address is stored.';

CREATE FUNCTION @extschema@.connection_cause_prune(
    p_older_than interval DEFAULT '7 days'
)
RETURNS TABLE (
    snapshots    bigint,
    history_rows bigint
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_cutoff  timestamptz;
    v_history bigint;
    v_samples bigint;
BEGIN
    IF p_older_than IS NULL OR p_older_than < interval '0' THEN
        RAISE EXCEPTION 'connection_cause_prune: the interval must not be negative or null'
          USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_cutoff := now() - p_older_than;
    DELETE FROM @extschema@.connection_cause_history h WHERE h.sampled_at < v_cutoff;
    GET DIAGNOSTICS v_history = ROW_COUNT;
    DELETE FROM @extschema@.connection_cause_snapshot s WHERE s.sampled_at < v_cutoff;
    GET DIAGNOSTICS v_samples = ROW_COUNT;
    RETURN QUERY SELECT v_samples, v_history;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_prune(interval) IS
  'Delete samples and their history older than the interval and return the rows removed. The default '
  'keeps 7 days. Nothing schedules it. Deleted rows remain in backups, WAL and replicas.';

-- Review: who held the slots at a past moment. The nearest sample at or before the moment is used,
-- never a later one, and the row says how far before the moment it was taken.
CREATE FUNCTION @extschema@.connection_cause_at(
    p_at       timestamptz,
    p_max_gap  interval DEFAULT '15 minutes'
)
RETURNS TABLE (
    sampled_at        timestamptz,
    sample_gap        interval,
    rank              integer,
    role_name         text,
    database_name     text,
    application_name  text,
    state             text,
    connections       bigint,
    share_of_limit    numeric,
    oldest_age        interval,
    oldest_xact_age   interval,
    server_limit      integer,
    certainty         text,
    detail            text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    s record;
BEGIN
    SELECT * INTO s
      FROM @extschema@.connection_cause_snapshot x
     WHERE x.sampled_at <= p_at
     ORDER BY x.sampled_at DESC
     LIMIT 1;
    IF s.sampled_at IS NULL THEN
        RETURN QUERY SELECT NULL::timestamptz, NULL::interval, NULL::integer, NULL::text, NULL::text,
                            NULL::text, 'not established'::text, NULL::bigint, NULL::numeric,
                            NULL::interval, NULL::interval, NULL::integer, 'not established'::text,
                            format('no sample was taken at or before %s', p_at);
        RETURN;
    END IF;
    IF p_at - s.sampled_at > coalesce(p_max_gap, interval '0') THEN
        RETURN QUERY SELECT s.sampled_at, p_at - s.sampled_at, NULL::integer, NULL::text, NULL::text,
                            NULL::text, 'not established'::text, NULL::bigint, NULL::numeric,
                            NULL::interval, NULL::interval, s.server_limit, 'not established'::text,
                            format('the nearest earlier sample is %s before %s, more than the %s allowed; sessions may have come and gone in between',
                                   p_at - s.sampled_at, p_at, coalesce(p_max_gap, interval '0'));
        RETURN;
    END IF;
    RETURN QUERY
    SELECT s.sampled_at, p_at - s.sampled_at,
           (row_number() OVER (ORDER BY h.connections DESC, h.role_name, h.database_name,
                                        h.application_name, h.state))::integer,
           h.role_name, h.database_name, h.application_name, h.state, h.connections,
           round(h.connections::numeric / nullif(s.server_limit, 0), 3),
           h.oldest_age, h.oldest_xact_age, s.server_limit, 'measured'::text,
           CASE WHEN s.unattributed_rows > 0
                THEN format('sampled %s before the moment; %s rows could not be attributed in that sample', p_at - s.sampled_at, s.unattributed_rows)
                ELSE format('sampled %s before the moment', p_at - s.sampled_at) END
      FROM @extschema@.connection_cause_history h
     WHERE h.sampled_at = s.sampled_at
     ORDER BY 3;
    IF NOT FOUND THEN
        RETURN QUERY SELECT s.sampled_at, p_at - s.sampled_at, NULL::integer, NULL::text, NULL::text,
                            NULL::text, 'none'::text, 0::bigint, 0::numeric, NULL::interval,
                            NULL::interval, s.server_limit, 'measured'::text,
                            'the sample recorded no attributable client session'::text;
    END IF;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_at(timestamptz, interval) IS
  'Who held the client slots at a past moment, from the nearest sample at or before it (no further '
  'back than p_max_gap, 15 minutes by default). Ranked by sessions held. Read-only.';

-- Review: each holder across a window, all states together.
CREATE FUNCTION @extschema@.connection_cause_trend(
    p_window interval DEFAULT '1 day'
)
RETURNS TABLE (
    role_name           text,
    database_name       text,
    application_name    text,
    samples_present     bigint,
    samples_in_window   bigint,
    peak_connections    bigint,
    peak_at             timestamptz,
    peak_share_of_limit numeric,
    latest_connections  bigint,
    first_seen          timestamptz,
    last_seen           timestamptz
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH win AS (
  SELECT s.sampled_at, s.server_limit
    FROM @extschema@.connection_cause_snapshot s
   WHERE s.sampled_at >= now() - p_window
),
latest AS (
  SELECT max(w.sampled_at) AS sampled_at FROM win w
),
per_sample AS (
  SELECT h.role_name, h.database_name, h.application_name, h.sampled_at, w.server_limit,
         sum(h.connections)::bigint AS connections
    FROM @extschema@.connection_cause_history h
    JOIN win w ON w.sampled_at = h.sampled_at
   GROUP BY h.role_name, h.database_name, h.application_name, h.sampled_at, w.server_limit
),
peaks AS (
  SELECT DISTINCT ON (p.role_name, p.database_name, p.application_name)
         p.role_name, p.database_name, p.application_name, p.connections, p.sampled_at, p.server_limit
    FROM per_sample p
   ORDER BY p.role_name, p.database_name, p.application_name, p.connections DESC, p.sampled_at DESC
)
SELECT p.role_name, p.database_name, p.application_name,
       count(*)::bigint,
       (SELECT count(*) FROM win)::bigint,
       k.connections, k.sampled_at,
       round(k.connections::numeric / nullif(k.server_limit, 0), 3),
       coalesce(max(p.connections) FILTER (WHERE p.sampled_at = (SELECT l.sampled_at FROM latest l)), 0)::bigint,
       min(p.sampled_at), max(p.sampled_at)
  FROM per_sample p
  JOIN peaks k ON k.role_name = p.role_name AND k.database_name = p.database_name
              AND k.application_name = p.application_name
 GROUP BY p.role_name, p.database_name, p.application_name, k.connections, k.sampled_at, k.server_limit
 ORDER BY k.connections DESC, p.role_name, p.database_name, p.application_name;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_trend(interval) IS
  'Each holder (role, database, application, all states together) across the window: samples it was '
  'present in, its peak and when, its share of the server limit at the peak, and its count in the '
  'latest sample. Read-only.';

-- Detect. One standing alert per holder (role, database, application, all states together). The rungs
-- are shares of the server limit (max_connections less both reserves) at the latest sample: onset at
-- 25 percent with at least 5 sessions, then 50, 75 and 90 percent. A level rises only when the holder
-- reaches a higher rung than at the last notification. It clears below 12.5 percent (half the onset,
-- so a holder hovering at 25 percent does not flap), or when the holder is gone from a sample that
-- attributed every row. Both alert functions read the latest sample, never pg_stat_activity.
CREATE TABLE @extschema@.connection_cause_alert (
    alert            text NOT NULL CHECK (alert IN ('holder piling up')),
    object           text NOT NULL,
    subject          text NOT NULL,
    role_name        text NOT NULL,
    database_name    text NOT NULL,
    application_name text NOT NULL,
    level            integer NOT NULL,
    notified_rung    numeric NOT NULL,
    notified_value   bigint NOT NULL,
    peak_value       bigint NOT NULL,
    first_seen       timestamptz NOT NULL,
    last_notified    timestamptz NOT NULL,
    PRIMARY KEY (alert, object)
);

COMMENT ON TABLE @extschema@.connection_cause_alert IS
  'Connection alerts currently standing: the incident state, not a history. notified_rung is the '
  'share of the server limit reached at the last notification (0.25, 0.5, 0.75 or 0.9); '
  'notified_value and peak_value are session counts.';

REVOKE ALL ON TABLE @extschema@.connection_cause_alert FROM PUBLIC;

-- The rung a share of the server limit has reached, or NULL below the onset. Pure.
CREATE FUNCTION @extschema@.connection_cause_rung(p_connections bigint, p_server_limit integer)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE
           WHEN p_connections IS NULL OR p_server_limit IS NULL OR p_server_limit <= 0 OR p_connections < 5 THEN NULL
           WHEN p_connections::numeric >= 0.90 * p_server_limit THEN 0.90
           WHEN p_connections::numeric >= 0.75 * p_server_limit THEN 0.75
           WHEN p_connections::numeric >= 0.50 * p_server_limit THEN 0.50
           WHEN p_connections::numeric >= 0.25 * p_server_limit THEN 0.25
         END;
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_rung(bigint, integer) IS
  'Internal: the alert rung (0.25, 0.5, 0.75, 0.9 of the server limit) a holder''s session count has '
  'reached, or NULL below 25 percent or under 5 sessions.';

CREATE FUNCTION @extschema@.connection_cause_notify()
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    c         record;
    a         record;
    v_last    record;
    v_level   integer;
    v_prev    integer;
    v_object  text;
    v_subject text;
    v_count   bigint := 0;
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'connection_cause_notify: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
    END IF;
    SELECT * INTO v_last FROM @extschema@.connection_cause_snapshot s ORDER BY s.sampled_at DESC LIMIT 1;
    IF v_last.sampled_at IS NULL THEN
        RETURN 0;
    END IF;

    FOR c IN
        SELECT h.role_name, h.database_name, h.application_name,
               sum(h.connections)::bigint AS connections,
               coalesce(sum(h.connections) FILTER (WHERE h.state = 'idle'), 0)::bigint AS idle,
               coalesce(sum(h.connections) FILTER (WHERE h.state LIKE 'idle in transaction%'), 0)::bigint AS idle_in_transaction,
               coalesce(sum(h.connections) FILTER (WHERE h.state = 'active'), 0)::bigint AS active,
               @extschema@.connection_cause_rung(sum(h.connections)::bigint, v_last.server_limit) AS rung
          FROM @extschema@.connection_cause_history h
         WHERE h.sampled_at = v_last.sampled_at
         GROUP BY h.role_name, h.database_name, h.application_name
        HAVING @extschema@.connection_cause_rung(sum(h.connections)::bigint, v_last.server_limit) IS NOT NULL
         ORDER BY h.role_name, h.database_name, h.application_name
    LOOP
        v_object := json_build_array(c.role_name, c.database_name, c.application_name)::text;
        v_subject := format('connections held by role %s, database %s, application %s',
                            c.role_name, c.database_name, c.application_name);

        SELECT * INTO a FROM @extschema@.connection_cause_alert x
         WHERE x.alert = 'holder piling up' AND x.object = v_object;
        IF NOT FOUND THEN
            v_level := 1;
            v_prev := NULL;
            INSERT INTO @extschema@.connection_cause_alert
                (alert, object, subject, role_name, database_name, application_name, level,
                 notified_rung, notified_value, peak_value, first_seen, last_notified)
            VALUES ('holder piling up', v_object, v_subject, c.role_name, c.database_name,
                    c.application_name, 1, c.rung, c.connections, c.connections, now(), now());
        ELSIF c.rung > a.notified_rung THEN
            v_level := a.level + 1;
            v_prev := a.level;
            v_subject := a.subject;
            UPDATE @extschema@.connection_cause_alert x
               SET level = v_level, notified_rung = c.rung, notified_value = c.connections,
                   peak_value = greatest(x.peak_value, c.connections), last_notified = now()
             WHERE x.alert = a.alert AND x.object = a.object;
        ELSE
            UPDATE @extschema@.connection_cause_alert x
               SET peak_value = greatest(x.peak_value, c.connections)
             WHERE x.alert = a.alert AND x.object = a.object;
            CONTINUE;
        END IF;

        PERFORM pg_notify('connection_cause', json_build_object(
            'tool',                'pg_connection_cause',
            'channel',             'connection_cause',
            'event',               'alerting',
            'subject',             v_subject,
            'sampled_at',          now(),
            'level',               v_level,
            'previous_level',      v_prev,
            'alert',               'holder piling up',
            'object',              v_object,
            'role_name',           c.role_name,
            'database_name',       c.database_name,
            'application_name',    c.application_name,
            'connections',         c.connections,
            'idle',                c.idle,
            'idle_in_transaction', c.idle_in_transaction,
            'active',              c.active,
            'server_limit',        v_last.server_limit,
            'share_of_limit',      round(c.connections::numeric / v_last.server_limit, 3),
            'rung',                c.rung,
            'sample_time',         v_last.sampled_at
        )::text);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_notify() IS
  'Send alerting on the connection_cause channel for each holder (role, database, application) that '
  'holds at least 25 percent of the server limit and at least 5 sessions in the latest sample, and '
  'again when it reaches 50, 75 or 90 percent. Names, counts and shares only; no query text, pid or address.';

CREATE FUNCTION @extschema@.connection_cause_notify_resolved()
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    a        record;
    v_last   record;
    v_now    bigint;
    v_reason text;
    v_count  bigint := 0;
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'connection_cause_notify_resolved: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
    END IF;
    SELECT * INTO v_last FROM @extschema@.connection_cause_snapshot s ORDER BY s.sampled_at DESC LIMIT 1;
    IF v_last.sampled_at IS NULL THEN
        RETURN 0;
    END IF;
    -- A sample that could not attribute every row may have hidden this holder's sessions: it clears
    -- nothing.
    IF v_last.unattributed_rows > 0 THEN
        RETURN 0;
    END IF;

    FOR a IN SELECT * FROM @extschema@.connection_cause_alert ORDER BY alert, object LOOP
        SELECT coalesce(sum(h.connections), 0)::bigint INTO v_now
          FROM @extschema@.connection_cause_history h
         WHERE h.sampled_at = v_last.sampled_at
           AND h.role_name = a.role_name AND h.database_name = a.database_name
           AND h.application_name = a.application_name;
        IF v_now = 0 THEN
            v_reason := 'the holder has no session in the latest sample';
        ELSIF v_last.server_limit > 0 AND v_now::numeric < 0.125 * v_last.server_limit THEN
            v_reason := format('the holder has %s sessions, under 12.5 percent of the server limit of %s',
                               v_now, v_last.server_limit);
        ELSE
            CONTINUE;
        END IF;

        DELETE FROM @extschema@.connection_cause_alert x WHERE x.alert = a.alert AND x.object = a.object;
        PERFORM pg_notify('connection_cause', json_build_object(
            'tool',             'pg_connection_cause',
            'channel',          'connection_cause',
            'event',            'cleared',
            'subject',          a.subject,
            'sampled_at',       now(),
            'level',            a.level,
            'alert',            a.alert,
            'object',           a.object,
            'role_name',        a.role_name,
            'database_name',    a.database_name,
            'application_name', a.application_name,
            'connections',      v_now,
            'peak_value',       a.peak_value,
            'first_seen',       a.first_seen,
            'reason',           v_reason,
            'sample_time',      v_last.sampled_at
        )::text);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.connection_cause_notify_resolved() IS
  'Send cleared once for each standing alert whose holder, in the latest sample, is gone or holds under '
  '12.5 percent of the server limit. A sample with unattributed rows clears nothing.';

REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_sample(timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_prune(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_at(timestamptz, interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_trend(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_rung(bigint, integer) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_notify() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.connection_cause_notify_resolved() FROM PUBLIC;
