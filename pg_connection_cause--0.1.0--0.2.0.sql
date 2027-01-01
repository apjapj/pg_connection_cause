-- pg_connection_cause 0.1.0 to 0.2.0: the release-permission fix, Detect and Review.
\echo Use "ALTER EXTENSION pg_connection_cause UPDATE TO '0.2.0'" to load this file. \quit

-- Fix: connection_cause_command() said a role could not signal its own sessions unless it had
-- pg_signal_backend. The server lets a role signal any non-superuser session whose role it has the
-- privileges of, its own included (PostgreSQL 14 to 19). CREATE OR REPLACE keeps the grants.
CREATE OR REPLACE FUNCTION @extschema@.connection_cause_command(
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
