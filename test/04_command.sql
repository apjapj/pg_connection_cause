-- 04_command.sql: the Act function prints one command, never runs it, and refuses the session it
-- cannot safely signal. dblink is a test fixture only.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_cmd_reader') THEN
        EXECUTE 'DROP OWNED BY cc_cmd_reader';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_cmd_reader;
CREATE ROLE cc_cmd_reader LOGIN;
GRANT EXECUTE ON FUNCTION public.connection_cause_command(integer, interval, interval) TO cc_cmd_reader;

BEGIN;

SELECT plan(15);

SELECT dblink_connect('cc_cmd_idle', format('dbname=%s application_name=cc_cmd_idle', current_database()));
SELECT dblink_connect('cc_cmd_active', format('dbname=%s application_name=cc_cmd_active', current_database()));
SELECT dblink_connect('cc_cmd_tx', format('dbname=%s application_name=cc_cmd_tx', current_database()));
SELECT dblink_connect('cc_cmd_priv', format('dbname=%s user=cc_cmd_reader application_name=cc_cmd_priv', current_database()));
SELECT dblink_exec('cc_cmd_tx', 'BEGIN');
SELECT dblink_send_query('cc_cmd_active', 'SELECT pg_sleep(30)');

DO $do$
DECLARE
    i int;
BEGIN
    FOR i IN 1..100 LOOP
        EXIT WHEN dblink_is_busy('cc_cmd_active') = 1;
        PERFORM pg_sleep(0.05);
    END LOOP;
END
$do$;

CREATE TEMP TABLE cc_cmd_pids AS
SELECT v.which, a.pid
  FROM (VALUES ('idle', 'cc_cmd_idle'),
               ('active', 'cc_cmd_active'),
               ('tx', 'cc_cmd_tx'),
               ('priv', 'cc_cmd_priv')) AS v(which, app)
  JOIN pg_stat_activity a ON a.application_name = v.app;

SELECT is(
    (SELECT action FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'active'))),
    'cancel',
    'an active session gets the cancel action'
);
SELECT ok(
    (SELECT command LIKE 'SELECT pg_cancel_backend(%'
       FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'active'))),
    'the active command is pg_cancel_backend'
);
SELECT is(
    (SELECT action FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'idle'),
                                                 '5 minutes', '1 minute')),
    'none',
    'an idle session below the threshold gets no command'
);
SELECT ok(
    (SELECT command IS NULL AND detail LIKE '%below the%threshold%'
       FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'idle'),
                                     '5 minutes', '1 minute')),
    'the too-young idle row says why it has no command'
);
SELECT is(
    (SELECT action FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'idle'),
                                                 '0 seconds', '1 minute')),
    'terminate',
    'an idle session at the threshold gets terminate'
);
SELECT ok(
    (SELECT command LIKE 'SELECT pg_terminate_backend(%'
       FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'idle'),
                                     '0 seconds', '1 minute')),
    'the idle command is pg_terminate_backend'
);
SELECT is(
    (SELECT action FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'tx'),
                                                 '5 minutes', '0 seconds')),
    'terminate',
    'an idle-in-transaction session at its threshold gets terminate'
);
SELECT ok(
    (SELECT loses LIKE '%uncommitted work is lost%'
       FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'tx'),
                                     '5 minutes', '0 seconds')),
    'the idle-in-transaction row names uncommitted work'
);
SELECT is(
    (SELECT age_basis FROM connection_cause_command((SELECT pid FROM cc_cmd_pids WHERE which = 'tx'),
                                                    '5 minutes', '0 seconds')),
    'transaction',
    'the idle-in-transaction age is measured from the transaction'
);
SELECT is(
    (SELECT action FROM connection_cause_command(pg_backend_pid())),
    'none',
    'the reading session gets no command'
);
SELECT is(
    (SELECT action FROM connection_cause_command(2147483647)),
    'none',
    'a missing pid gets no command'
);
SELECT ok(
    (SELECT certainty = 'not established' AND detail LIKE '%not present%'
       FROM connection_cause_command(2147483647)),
    'a missing pid is not established'
);
SELECT ok(
    dblink_is_busy('cc_cmd_active') = 1,
    'printing a cancel did not run it; the active session is still busy'
);
SELECT is(
    (SELECT v FROM dblink('cc_cmd_idle', 'SELECT 1') AS t(v integer)),
    1,
    'printing a terminate did not run it; the idle session still answers'
);

SELECT pid AS priv_pid FROM cc_cmd_pids WHERE which = 'priv' \gset
SET ROLE cc_cmd_reader;
SELECT is(
    (SELECT action FROM connection_cause_command(:priv_pid)),
    'none',
    'a caller without pg_signal_backend gets no command'
);
RESET ROLE;

SELECT dblink_cancel_query('cc_cmd_active');
SELECT dblink_disconnect('cc_cmd_idle');
SELECT dblink_disconnect('cc_cmd_active');
SELECT dblink_disconnect('cc_cmd_tx');
SELECT dblink_disconnect('cc_cmd_priv');

DROP TABLE IF EXISTS pg_temp.cc_cmd_pids;

SELECT * FROM finish();
ROLLBACK;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_cmd_reader') THEN
        EXECUTE 'DROP OWNED BY cc_cmd_reader';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_cmd_reader;
