-- 01_connection_cause.sql: Diagnose on real sessions. dblink is a test fixture only; the extension
-- does not depend on it. The test creates roles outside the transaction because dblink opens a
-- separate backend that must see them.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_test_reader') THEN
        EXECUTE 'DROP OWNED BY cc_test_reader';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_test_reader;
DROP ROLE IF EXISTS cc_test_role;
CREATE ROLE cc_test_role LOGIN CONNECTION LIMIT 1;
CREATE ROLE cc_test_reader LOGIN;

GRANT EXECUTE ON FUNCTION public.connection_cause() TO cc_test_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_text() TO cc_test_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_sessions(name, name, text, text) TO cc_test_reader;

BEGIN;

SELECT plan(24);



DO $do$
BEGIN
    EXECUTE format('ALTER DATABASE %I CONNECTION LIMIT 50', current_database());
END
$do$;

SELECT dblink_connect('cc_idle1', format('dbname=%s application_name=cc_idle_app', current_database()));
SELECT dblink_connect('cc_idle2', format('dbname=%s application_name=cc_idle_app', current_database()));
SELECT dblink_connect('cc_tx', format('dbname=%s application_name=cc_tx_app', current_database()));
SELECT dblink_connect('cc_active', format('dbname=%s application_name=cc_active_app', current_database()));
SELECT dblink_connect('cc_role', format('dbname=%s user=cc_test_role application_name=cc_role_app', current_database()));
SELECT dblink_connect('cc_blank', format('dbname=%s application_name=cc_blank_app', current_database()));
SELECT dblink_exec('cc_tx', 'BEGIN');
SELECT dblink_exec('cc_blank', 'SET application_name = '''' ');
SELECT dblink_send_query('cc_active', 'SELECT pg_sleep(30)');

DO $do$
DECLARE
    attempt int;
    state_seen text;
BEGIN
    FOR attempt IN 1..600 LOOP
        EXIT WHEN dblink_is_busy('cc_active') = 1
              AND EXISTS (
                  SELECT 1 FROM pg_stat_activity
                   WHERE application_name = 'cc_active_app'
                     AND state = 'active'
              );
        PERFORM pg_sleep(0.1);
        -- pg_stat_activity is read once per transaction and this block is one transaction:
        -- without a fresh snapshot the loop keeps seeing the session as it was at the first look.
        PERFORM pg_stat_clear_snapshot();
    END LOOP;

    IF dblink_is_busy('cc_active') <> 1 OR NOT EXISTS (
        SELECT 1 FROM pg_stat_activity
         WHERE application_name = 'cc_active_app'
           AND state = 'active'
    ) THEN
        SELECT format(
                 'dblink_is_busy=%s state=%s wait_event_type=%s wait_event=%s query=%s',
                 dblink_is_busy('cc_active'),
                 (SELECT state FROM pg_stat_activity WHERE application_name = 'cc_active_app'),
                 (SELECT wait_event_type FROM pg_stat_activity WHERE application_name = 'cc_active_app'),
                 (SELECT wait_event FROM pg_stat_activity WHERE application_name = 'cc_active_app'),
                 (SELECT query FROM pg_stat_activity WHERE application_name = 'cc_active_app')
               )
          INTO state_seen;
        RAISE EXCEPTION 'cc_active did not become active after 60s: %', state_seen;
    END IF;
END
$do$;

SELECT is(
    (SELECT connections FROM connection_cause()
      WHERE application_name = 'cc_idle_app' AND state = 'idle'),
    2::bigint,
    'two idle sessions with the same role, database and application form one group'
);

SELECT is(
    (SELECT state FROM connection_cause() WHERE application_name = 'cc_tx_app'),
    'idle in transaction',
    'an idle-in-transaction session is reported as such'
);

SELECT is(
    (SELECT state FROM connection_cause() WHERE application_name = 'cc_active_app'),
    'active',
    'an active session is reported as such'
);

SELECT ok(
    (SELECT rank FROM connection_cause() WHERE application_name = 'cc_tx_app')
      < (SELECT rank FROM connection_cause() WHERE application_name = 'cc_active_app'),
    'idle in transaction ranks before active when the slot count ties'
);

SELECT is(
    (SELECT role_limit FROM connection_cause() WHERE application_name = 'cc_role_app'),
    1,
    'the per-role connection limit is reported'
);

SELECT is(
    (SELECT role_name FROM connection_cause() WHERE application_name = 'cc_role_app'),
    'cc_test_role'::name,
    'the holder is attributed to the role that owns the session'
);

SELECT is(
    (SELECT database_limit FROM connection_cause() WHERE application_name = 'cc_role_app'),
    50,
    'the per-database connection limit is reported for a non-superuser group'
);

SELECT ok(
    (SELECT server_limit > 0
       AND role_limit IS NULL
        FROM connection_cause()
       WHERE application_name = 'cc_idle_app'
       LIMIT 1),
    'the server cap is positive and an unlimited role has a null role cap'
);

SELECT ok(
    EXISTS (
        SELECT 1 FROM connection_cause_text()
         WHERE connection_cause_text LIKE '%idle in transaction%'
    ),
    'the text function renders the state'
);

SELECT is(
    (SELECT count(*)
       FROM connection_cause_sessions('postgres'::name, current_database()::name,
                                      'cc_idle_app', 'idle')),
    2::bigint,
    'the session reader returns the pids in the group'
);

SELECT is(
    (SELECT state FROM connection_cause() WHERE application_name = 'no application_name'),
    'idle',
    'an empty application name is grouped as no application_name'
);

SELECT ok(
    (SELECT certainty = 'derived' AND cardinality(unknowns) >= 4
       FROM connection_cause()
      WHERE application_name = 'cc_idle_app' AND state = 'idle')
    AND EXISTS (
        SELECT 1 FROM connection_cause_text()
         WHERE connection_cause_text LIKE '%certainty derived%'
           AND connection_cause_text LIKE '%caveats:%'
    ),
    'holder rows are derived, and the text renders the certainty and caveats'
);

SELECT ok(
    CASE WHEN current_setting('server_version_num')::int < 160000
         THEN EXISTS (
                  SELECT 1
                    FROM connection_cause() c
                    CROSS JOIN LATERAL unnest(c.unknowns) AS u(message)
                   WHERE c.application_name = 'cc_idle_app'
                     AND c.state = 'idle'
                     AND u.message LIKE '%reserved_connections%'
              )
              AND EXISTS (
                  SELECT 1 FROM connection_cause_text()
                   WHERE connection_cause_text LIKE '%reserved_connections%'
              )
         ELSE NOT EXISTS (
                  SELECT 1
                    FROM connection_cause() c
                    CROSS JOIN LATERAL unnest(c.unknowns) AS u(message)
                   WHERE c.application_name = 'cc_idle_app'
                     AND c.state = 'idle'
                     AND u.message LIKE '%reserved_connections%'
              )
              AND NOT EXISTS (
                  SELECT 1 FROM connection_cause_text()
                   WHERE connection_cause_text LIKE '%reserved_connections%'
              )
    END,
    'the reserved_connections caveat is present and rendered only where the setting is absent'
);

CREATE TEMP TABLE cc_hidden_counts (phase text, rows bigint);
SELECT dblink_connect('cc_hidden_probe', format('dbname=%s user=cc_test_reader application_name=cc_hidden_probe', current_database()));
INSERT INTO cc_hidden_counts
SELECT 'before', rows
  FROM dblink('cc_hidden_probe',
              $$SELECT max(unattributed_rows)::bigint
                  FROM connection_cause()
                 WHERE certainty = 'not established'$$)
       AS t(rows bigint);

SET ROLE cc_test_reader;

SELECT ok(
    EXISTS (
        SELECT 1
          FROM connection_cause()
         WHERE certainty = 'not established'
           AND state = 'not established'
           AND connections IS NULL
           AND unattributed_rows > 0
           AND role_name IS NULL
           AND database_name IS NULL
           AND application_name IS NULL
    ),
    'without pg_read_all_stats the hidden rows are one not-established row with a separate count'
);

SELECT ok(
    EXISTS (
        SELECT 1 FROM connection_cause_text()
         WHERE connection_cause_text LIKE 'not established:%'
    ),
    'the text function renders the hidden not-established row'
);

SELECT ok(
    (SELECT count(pid) = 0 AND count(*) = 1 AND bool_and(certainty = 'not established')
       FROM connection_cause_sessions(NULL::name, NULL::name, NULL::text, 'not established'::text)),
    'a not-established group returns no pids, only the row that counts the hidden sessions'
);

SELECT ok(
    (SELECT count(pid) = 0 AND count(*) = 1
            AND bool_and(certainty = 'not established' AND state = 'not established'
                         AND detail LIKE '% pg_stat_activity rows are hidden from this role and may belong to this group%')
       FROM connection_cause_sessions(
         'postgres'::name, current_database()::name, 'cc_idle_app', 'idle')),
    'the session reader does not expose hidden client backends, and says they are hidden instead of returning nothing'
);

RESET ROLE;
SELECT dblink_connect('cc_hidden_extra', format('dbname=%s application_name=cc_hidden_extra', current_database()));
INSERT INTO cc_hidden_counts
SELECT 'after', rows
  FROM dblink('cc_hidden_probe',
              $$SELECT max(unattributed_rows)::bigint
                  FROM connection_cause()
                 WHERE certainty = 'not established'$$)
       AS t(rows bigint);

SELECT ok(
    (SELECT rows FROM cc_hidden_counts WHERE phase = 'after')
      >= (SELECT rows FROM cc_hidden_counts WHERE phase = 'before') + 1,
    'one more hidden session raises the unattributed row count'
);

SELECT dblink_cancel_query('cc_active');
SELECT dblink_disconnect('cc_idle1');
SELECT dblink_disconnect('cc_idle2');
SELECT dblink_disconnect('cc_tx');
SELECT dblink_disconnect('cc_active');
SELECT dblink_disconnect('cc_role');
SELECT dblink_disconnect('cc_blank');
SELECT dblink_disconnect('cc_hidden_extra');
SELECT dblink_disconnect('cc_hidden_probe');

DROP TABLE IF EXISTS pg_temp.cc_hidden_counts;


-- Moved from 00_install.sql at template adoption on 2026-10-26: the stage-specific object list.
SELECT is((SELECT extversion FROM pg_extension WHERE extname = 'pg_connection_cause'), '0.2.0', 'the extension reports version 0.2.0');
SELECT ok(to_regprocedure('public.connection_cause()') IS NOT NULL
          AND to_regprocedure('public.connection_cause_text()') IS NOT NULL
          AND to_regprocedure('public.connection_cause_sessions(name, name, text, text)') IS NOT NULL,
          'the Diagnose readers exist');
SELECT ok(to_regprocedure('public.connection_cause_command(integer, interval, interval)') IS NOT NULL,
          'the Act function is present');
SELECT is((SELECT count(*)::int FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                       WHERE n.nspname = 'public' AND c.relname IN ('connection_cause_snapshot', 'connection_cause_history','connection_cause_alert')),
          3, 'the 0.2.0 snapshot, history and alert tables exist');
SELECT is((SELECT string_agg(p.proname, ',' ORDER BY p.proname)
             FROM pg_depend d JOIN pg_proc p ON p.oid = d.objid
            WHERE d.refobjid = (SELECT oid FROM pg_extension WHERE extname = 'pg_connection_cause')
              AND (p.prosrc ~* '(^|[^a-z_])notify([^a-z_]|$)' OR p.prosrc ~* 'pg_notify')),
          'connection_cause_notify,connection_cause_notify_resolved',
          'only the two alert functions send a NOTIFY');
SELECT ok(NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
                       AND p.proname IN ('connection_cause','connection_cause_text','connection_cause_sessions')
                       AND p.prosrc ~* 'pg_(cancel|terminate)_backend'),
          'no Diagnose reader calls cancel or terminate');

SELECT * FROM finish();
ROLLBACK;

DROP OWNED BY cc_test_reader;
DROP ROLE IF EXISTS cc_test_reader;
DROP ROLE IF EXISTS cc_test_role;
