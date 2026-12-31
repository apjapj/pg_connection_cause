-- 02_defects.sql: regression cases for the Diagnose contract. These are the cases a refactor is most
-- likely to break: the reserved-slot arithmetic, self-exclusion, text completeness, the group filter
-- and the database-bound cross-check. dblink is a test fixture only.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

BEGIN;

SELECT plan(5);

SELECT dblink_connect('cc_d_idle', format('dbname=%s application_name=cc_d_idle', current_database()));
SELECT dblink_connect('cc_d_active', format('dbname=%s application_name=cc_d_active', current_database()));
SELECT dblink_send_query('cc_d_active', 'SELECT pg_sleep(30)');

DO $do$
DECLARE
    attempt int;
    state_seen text;
BEGIN
    FOR attempt IN 1..600 LOOP
        EXIT WHEN dblink_is_busy('cc_d_active') = 1
              AND EXISTS (
                  SELECT 1 FROM pg_stat_activity
                   WHERE application_name = 'cc_d_active'
                     AND state = 'active'
              );
        PERFORM pg_sleep(0.1);
        -- pg_stat_activity is read once per transaction and this block is one transaction:
        -- without a fresh snapshot the loop keeps seeing the session as it was at the first look.
        PERFORM pg_stat_clear_snapshot();
    END LOOP;

    IF dblink_is_busy('cc_d_active') <> 1 OR NOT EXISTS (
        SELECT 1 FROM pg_stat_activity
         WHERE application_name = 'cc_d_active'
           AND state = 'active'
    ) THEN
        SELECT format(
                 'dblink_is_busy=%s state=%s wait_event_type=%s wait_event=%s query=%s',
                 dblink_is_busy('cc_d_active'),
                 (SELECT state FROM pg_stat_activity WHERE application_name = 'cc_d_active'),
                 (SELECT wait_event_type FROM pg_stat_activity WHERE application_name = 'cc_d_active'),
                 (SELECT wait_event FROM pg_stat_activity WHERE application_name = 'cc_d_active'),
                 (SELECT query FROM pg_stat_activity WHERE application_name = 'cc_d_active')
               )
          INTO state_seen;
        RAISE EXCEPTION 'cc_d_active did not become active after 60s: %', state_seen;
    END IF;
END
$do$;

SELECT is(
    (SELECT server_limit
       FROM connection_cause()
      WHERE application_name = 'cc_d_idle'),
    current_setting('max_connections')::int
      - current_setting('superuser_reserved_connections')::int
      - coalesce(nullif(current_setting('reserved_connections', true), '')::int, 0),
    'the server cap subtracts every reserved-slot setting the major exposes'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1 FROM connection_cause()
         WHERE oldest_pid = pg_backend_pid()
    ),
    'the reading session is not reported as a holder'
);

SELECT is(
    (SELECT count(*) FROM connection_cause_text()),
    (SELECT count(*) FROM connection_cause()),
    'the text function renders every row, including not-established rows'
);

SELECT ok(
    (SELECT bool_and(application_name = 'cc_d_idle')
       FROM connection_cause_sessions('postgres'::name, current_database()::name,
                                      'cc_d_idle', 'idle')),
    'the session reader returns only the named group'
);

SELECT is(
    (SELECT count(*)
       FROM connection_cause()
      WHERE certainty = 'not established'
        AND state = 'not established'
        AND unknowns[1] LIKE 'pg_stat_database.numbackends%'),
    0::bigint,
    'the database-bound cross-check does not fire on a normal visible server'
);

SELECT dblink_cancel_query('cc_d_active');
SELECT dblink_disconnect('cc_d_idle');
SELECT dblink_disconnect('cc_d_active');

SELECT * FROM finish();
ROLLBACK;
