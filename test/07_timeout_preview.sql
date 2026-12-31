-- 07_timeout_preview.sql: what a proposed idle timeout would reach, with nothing set. dblink is a
-- test fixture only. The role and its setting are created outside the transaction because the
-- dblink sessions are separate backends that must see them at login.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_tp_role') THEN
        EXECUTE 'DROP OWNED BY cc_tp_role';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_tp_role;
CREATE ROLE cc_tp_role LOGIN;
ALTER ROLE cc_tp_role SET idle_session_timeout = '7min';

BEGIN;

SELECT plan(11);

-- two idle sessions that take the server value, one under a role setting, one idle in a transaction
SELECT dblink_connect('cc_tp_s1', format('dbname=%s application_name=cc_tp_srv', current_database()));
SELECT dblink_connect('cc_tp_s2', format('dbname=%s application_name=cc_tp_srv', current_database()));
SELECT dblink_connect('cc_tp_r', format('dbname=%s user=cc_tp_role application_name=cc_tp_role_app', current_database()));
SELECT dblink_connect('cc_tp_x', format('dbname=%s application_name=cc_tp_xact', current_database()));
SELECT dblink_exec('cc_tp_x', 'BEGIN');

-- Wait until every fixture session is idle and has been idle for more than a second.
DO $do$
BEGIN
    FOR attempt IN 1..300 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN (SELECT count(*) FROM pg_stat_activity
                    WHERE application_name IN ('cc_tp_srv', 'cc_tp_role_app') AND state = 'idle'
                      AND clock_timestamp() - state_change > interval '1.2 seconds') = 3
              AND EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE application_name = 'cc_tp_xact' AND state = 'idle in transaction'
                             AND clock_timestamp() - state_change > interval '1.2 seconds');
        PERFORM pg_sleep(0.1);
    END LOOP;
END
$do$;
SELECT pg_stat_clear_snapshot();

CREATE TEMP TABLE cc_tp_rows AS
SELECT * FROM connection_cause_timeout_preview('1 second', '1 second');

SELECT is(
    (SELECT idle_at_least FROM cc_tp_rows WHERE application_name = 'cc_tp_srv' AND state = 'idle'),
    2::bigint,
    'both idle sessions of the server-value group have been idle for at least the proposed value'
);
SELECT is(
    (SELECT server_value_applies FROM cc_tp_rows WHERE application_name = 'cc_tp_srv' AND state = 'idle'),
    'yes',
    'a server-wide value reaches a group whose timeout comes from the server'
);
SELECT is(
    (SELECT server_value_applies FROM cc_tp_rows WHERE application_name = 'cc_tp_role_app'),
    'no: the role setting wins over a server value',
    'a role setting wins over a server-wide value, and the preview says so'
);
SELECT is(
    (SELECT current_timeout FROM cc_tp_rows WHERE application_name = 'cc_tp_role_app'),
    interval '7 minutes',
    'the current timeout of the role group is its role setting'
);
SELECT ok(
    (SELECT idle_at_least = 1 AND timeout_setting = 'idle_in_transaction_session_timeout'
            AND detail LIKE '%rolls back its open transaction%'
       FROM cc_tp_rows WHERE application_name = 'cc_tp_xact'),
    'the idle-in-transaction group is previewed with its own setting and says that ending it rolls back'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM cc_tp_rows WHERE application_name LIKE 'cc_tp%'
                   AND detail NOT LIKE '%ends a session only after its next command%'),
    'every row says that a changed value does not end a session that is already idle'
);
SELECT is(
    (SELECT idle_at_least FROM connection_cause_timeout_preview('1 hour', NULL)
      WHERE application_name = 'cc_tp_srv' AND state = 'idle'),
    0::bigint,
    'a longer value reaches no session that has not been idle that long'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM connection_cause_timeout_preview(NULL, '1 second')
                 WHERE application_name LIKE 'cc_tp%' AND state = 'idle'),
    'a NULL idle_session_timeout previews no idle group'
);
SELECT is(
    (SELECT count(*) FROM connection_cause_timeout_preview(NULL, NULL)),
    0::bigint,
    'with no value nothing is previewed'
);

-- A reader without pg_read_all_stats: other roles' sessions are hidden and counted, never named.
CREATE ROLE cc_tp_reader;
GRANT EXECUTE ON FUNCTION connection_cause(), connection_cause_timeout_preview(interval, interval) TO cc_tp_reader;
SET LOCAL ROLE cc_tp_reader;
CREATE TEMP TABLE cc_tp_reader_rows AS
SELECT * FROM connection_cause_timeout_preview('1 second', '1 second');
RESET ROLE;
SELECT ok(
    EXISTS (SELECT 1 FROM cc_tp_reader_rows WHERE role_name IS NULL AND state = 'not established'
               AND detail LIKE '% pg_stat_activity rows are hidden from this role%'),
    'a reader without stats rights gets one not-established row with the hidden count'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM cc_tp_reader_rows WHERE application_name LIKE 'cc_tp%'),
    'that reader sees no group of another role'
);

SELECT dblink_disconnect('cc_tp_s1');
SELECT dblink_disconnect('cc_tp_s2');
SELECT dblink_disconnect('cc_tp_r');
SELECT dblink_disconnect('cc_tp_x');

SELECT * FROM finish();
ROLLBACK;

DROP ROLE IF EXISTS cc_tp_role;
