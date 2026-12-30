-- 05_release_context.sql: what keeps each group alive and what it is doing. The timeout that would
-- release the group and where it comes from, the waits of its active sessions, the pool view and
-- the session-end counters. dblink is a test fixture only. Roles, the database and the settings are
-- created outside the transaction because the dblink sessions are separate backends that must see
-- them at login.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DROP DATABASE IF EXISTS cc_ctx_db;
DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_ctx_role') THEN
        EXECUTE 'DROP OWNED BY cc_ctx_role';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_ctx_role;
CREATE ROLE cc_ctx_role LOGIN;
CREATE DATABASE cc_ctx_db;
GRANT CONNECT ON DATABASE cc_ctx_db TO cc_ctx_role;
ALTER ROLE cc_ctx_role SET idle_session_timeout = '7min';
ALTER ROLE cc_ctx_role IN DATABASE cc_ctx_db SET idle_session_timeout = '3min';
ALTER DATABASE cc_ctx_db SET idle_in_transaction_session_timeout = '45s';
DROP TABLE IF EXISTS cc_ctx_lock;
CREATE TABLE cc_ctx_lock (id int);

BEGIN;

SELECT plan(19);

-- role-level and role-in-database timeouts, a database timeout, and the server value
SELECT dblink_connect('cc_ctx_r', format('dbname=%s user=cc_ctx_role application_name=cc_ctx_role_app', current_database()));
SELECT dblink_connect('cc_ctx_rd', 'dbname=cc_ctx_db user=cc_ctx_role application_name=cc_ctx_rd_app');
SELECT dblink_connect('cc_ctx_d', 'dbname=cc_ctx_db application_name=cc_ctx_db_app');
SELECT dblink_exec('cc_ctx_d', 'BEGIN');
SELECT dblink_connect('cc_ctx_s', format('dbname=%s application_name=cc_ctx_srv_app', current_database()));
-- a pool of three idle sessions
SELECT dblink_connect('cc_ctx_p1', format('dbname=%s application_name=cc_ctx_pool', current_database()));
SELECT dblink_connect('cc_ctx_p2', format('dbname=%s application_name=cc_ctx_pool', current_database()));
SELECT dblink_connect('cc_ctx_p3', format('dbname=%s application_name=cc_ctx_pool', current_database()));
-- one session waiting on a heavyweight lock, one on a timer
SELECT dblink_connect('cc_ctx_holder', format('dbname=%s application_name=cc_ctx_holder', current_database()));
SELECT dblink_exec('cc_ctx_holder', 'BEGIN');
SELECT dblink_exec('cc_ctx_holder', 'LOCK TABLE cc_ctx_lock IN ACCESS EXCLUSIVE MODE');
SELECT dblink_connect('cc_ctx_waiter', format('dbname=%s application_name=cc_ctx_waiter', current_database()));
SELECT dblink_send_query('cc_ctx_waiter', 'SELECT count(*) FROM cc_ctx_lock');
SELECT dblink_connect('cc_ctx_sleep', format('dbname=%s application_name=cc_ctx_sleeper', current_database()));
SELECT dblink_send_query('cc_ctx_sleep', 'SELECT pg_sleep(60)');

-- Wait for the condition, not for a fixed time: the waiter on the lock, the sleeper on its timer,
-- and the database session idle in its transaction.
DO $do$
BEGIN
    FOR attempt IN 1..600 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE application_name = 'cc_ctx_waiter' AND state = 'active'
                             AND wait_event_type = 'Lock')
              AND EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE application_name = 'cc_ctx_sleeper' AND state = 'active'
                             AND wait_event_type = 'Timeout')
              AND EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE application_name = 'cc_ctx_db_app' AND state = 'idle in transaction');
        PERFORM pg_sleep(0.1);
    END LOOP;
    PERFORM pg_stat_clear_snapshot();
    IF NOT EXISTS (SELECT 1 FROM pg_stat_activity
                    WHERE application_name = 'cc_ctx_waiter' AND wait_event_type = 'Lock') THEN
        RAISE EXCEPTION 'cc_ctx_waiter did not queue on the lock within 60s';
    END IF;
END
$do$;
SELECT pg_stat_clear_snapshot();

CREATE TEMP TABLE cc_ctx_rows AS SELECT * FROM connection_cause();
CREATE TEMP TABLE cc_ctx_text AS SELECT t FROM connection_cause_text() t;

SELECT is(
    (SELECT release_timeout FROM cc_ctx_rows WHERE application_name = 'cc_ctx_role_app'),
    interval '7 minutes',
    'a role-level idle_session_timeout applies to that role''s idle group'
);
SELECT is(
    (SELECT release_timeout_source FROM cc_ctx_rows WHERE application_name = 'cc_ctx_role_app'),
    'role',
    'its source is the role'
);
SELECT is(
    (SELECT release_timeout FROM cc_ctx_rows WHERE application_name = 'cc_ctx_rd_app'),
    interval '3 minutes',
    'a setting for the role in the database wins over the role-wide setting'
);
SELECT is(
    (SELECT release_timeout_source FROM cc_ctx_rows WHERE application_name = 'cc_ctx_rd_app'),
    'role in database',
    'its source is the role in the database'
);
SELECT ok(
    (SELECT release_timeout = interval '45 seconds'
            AND release_timeout_setting = 'idle_in_transaction_session_timeout'
            AND release_timeout_source = 'database'
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_db_app'),
    'an idle-in-transaction group gets the database''s idle_in_transaction_session_timeout'
);
SELECT ok(
    (SELECT release_timeout_source = 'server'
            AND release_timeout IS NOT DISTINCT FROM
                (SELECT CASE WHEN setting = '0' THEN NULL
                             ELSE make_interval(secs => setting::numeric / 1000) END
                   FROM pg_settings WHERE name = 'idle_session_timeout')
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_srv_app'),
    'a group with no override gets the server value, NULL when it is off'
);
SELECT ok(
    (SELECT count(*) = 1 FROM cc_ctx_text
      WHERE t LIKE '%application cc_ctx_srv_app%'
        AND (t LIKE '%no idle_session_timeout applies (server), so the server never closes these sessions%'
             OR current_setting('idle_session_timeout') <> '0')),
    'the text says when no timeout will ever close a group'
);
SELECT ok(
    (SELECT count(*) = 1 FROM cc_ctx_text
      WHERE t LIKE '%application cc_ctx_role_app%' AND t LIKE '%idle_session_timeout 00:07:00 (role)%'),
    'the text names the timeout and its source'
);
SELECT ok(
    (SELECT bool_and(release_timeout_setting = 'statement_timeout')
       FROM cc_ctx_rows WHERE application_name IN ('cc_ctx_waiter', 'cc_ctx_sleeper')),
    'an active group is released by statement_timeout'
);

SELECT ok(
    (SELECT lock_waiting = 1 AND other_waiting = 0
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_waiter'),
    'a session queued on a heavyweight lock counts as waiting on a lock'
);
SELECT ok(
    (SELECT lock_waiting = 0 AND other_waiting = 1
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_sleeper'),
    'a session waiting on a timer counts as waiting on another event'
);
SELECT ok(
    (SELECT EXISTS (SELECT 1 FROM unnest(unknowns) u WHERE u LIKE '1 of these sessions wait on a heavyweight lock%')
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_waiter'),
    'the lock wait is named as a caveat that points to the blocker reader'
);
SELECT ok(
    (SELECT lock_waiting = 0 AND other_waiting = 0
       FROM cc_ctx_rows WHERE application_name = 'cc_ctx_holder'),
    'the idle-in-transaction holder is not counted as waiting'
);

SELECT ok(
    (SELECT sessions = 3 AND idle = 3 AND active = 0 AND idle_over = 3
            AND finding LIKE 'no session is working; 3 of 3 have been idle for at least%'
       FROM connection_cause_pools('0 seconds') WHERE application_name = 'cc_ctx_pool'),
    'a pool of idle sessions is reported as doing no work'
);
SELECT ok(
    (SELECT idle_over = 0 AND finding IS NULL
       FROM connection_cause_pools('1 hour') WHERE application_name = 'cc_ctx_pool'),
    'sessions younger than the idle threshold are not counted as idle over it'
);
SELECT ok(
    (SELECT sessions = 1 AND active = 1 AND finding IS NULL
       FROM connection_cause_pools('0 seconds') WHERE application_name = 'cc_ctx_sleeper'),
    'a working session is not reported as an idle pool'
);

-- Session-end counters: terminate one session and wait until the server counts it.
CREATE TEMP TABLE cc_ctx_before AS
SELECT sessions_killed AS killed FROM pg_stat_database WHERE datname = current_database();
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'cc_ctx_srv_app';
DO $do$
BEGIN
    FOR attempt IN 1..300 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN (SELECT sessions_killed FROM pg_stat_database WHERE datname = current_database())
                  > (SELECT killed FROM cc_ctx_before);
        PERFORM pg_sleep(0.1);
    END LOOP;
END
$do$;
SELECT pg_stat_clear_snapshot();

SELECT ok(
    (SELECT sessions_killed > (SELECT killed FROM cc_ctx_before) AND finding LIKE '%terminated by an operator or a timeout%'
            AND certainty = 'measured'
       FROM connection_cause_churn() WHERE database_name = current_database()),
    'a terminated session is counted as killed in its database'
);
SELECT is(
    (SELECT count(*) FROM connection_cause_churn()),
    (SELECT count(*) FROM pg_stat_database WHERE datname IS NOT NULL),
    'every database has one churn row; the shared-object row is left out'
);
SELECT ok(
    (SELECT bool_and(EXISTS (SELECT 1 FROM unnest(unknowns) u WHERE u LIKE 'killed counts every pg_terminate_backend%'))
       FROM connection_cause_churn()),
    'the churn rows say that killed includes commands this tool printed'
);

SELECT * FROM finish();
ROLLBACK;

-- Cancel the busy queries first: a disconnected client does not stop a backend that is asleep or
-- queued, and the next file asserts a clean server.
SELECT dblink_cancel_query(c)
  FROM unnest(ARRAY['cc_ctx_waiter', 'cc_ctx_sleep']) AS c
 WHERE c = ANY (dblink_get_connections());
SELECT dblink_disconnect(c)
  FROM unnest(ARRAY['cc_ctx_r', 'cc_ctx_rd', 'cc_ctx_d', 'cc_ctx_p1', 'cc_ctx_p2', 'cc_ctx_p3',
                    'cc_ctx_holder', 'cc_ctx_waiter', 'cc_ctx_sleep']) AS c
 WHERE c = ANY (dblink_get_connections());
SELECT dblink_disconnect('cc_ctx_s') WHERE 'cc_ctx_s' = ANY (dblink_get_connections());
DROP TABLE IF EXISTS cc_ctx_lock;
DROP DATABASE IF EXISTS cc_ctx_db WITH (FORCE);
DROP ROLE IF EXISTS cc_ctx_role;
