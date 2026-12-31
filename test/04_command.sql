-- 04_command.sql: the Act function prints one command, never runs it, and refuses the session it
-- cannot safely signal. dblink is a test fixture only.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['cc_cmd_reader', 'cc_cmd_watch', 'cc_cmd_ops'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
        END IF;
    END LOOP;
END
$do$;
DROP ROLE IF EXISTS cc_cmd_reader;
DROP ROLE IF EXISTS cc_cmd_watch;
DROP ROLE IF EXISTS cc_cmd_ops;
CREATE ROLE cc_cmd_reader LOGIN;
CREATE ROLE cc_cmd_watch;
CREATE ROLE cc_cmd_ops;
GRANT pg_read_all_stats TO cc_cmd_watch;
GRANT pg_read_all_stats, pg_signal_backend TO cc_cmd_ops;
GRANT EXECUTE ON FUNCTION public.connection_cause_command(integer, interval, interval) TO cc_cmd_reader, cc_cmd_watch, cc_cmd_ops;

BEGIN;

SELECT plan(23);

SELECT dblink_connect('cc_cmd_idle', format('dbname=%s application_name=cc_cmd_idle', current_database()));
SELECT dblink_connect('cc_cmd_active', format('dbname=%s application_name=cc_cmd_active', current_database()));
SELECT dblink_connect('cc_cmd_tx', format('dbname=%s application_name=cc_cmd_tx', current_database()));
SELECT dblink_connect('cc_cmd_priv', format('dbname=%s user=cc_cmd_reader application_name=cc_cmd_priv', current_database()));
SELECT dblink_connect('cc_cmd_own', format('dbname=%s user=cc_cmd_reader application_name=cc_cmd_own', current_database()));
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
               ('priv', 'cc_cmd_priv'),
               ('own', 'cc_cmd_own')) AS v(which, app)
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
SELECT pid AS own_pid FROM cc_cmd_pids WHERE which = 'own' \gset
SELECT pid AS super_pid FROM cc_cmd_pids WHERE which = 'idle' \gset

-- 0.1.0 refused a role its own sessions unless it had pg_signal_backend. The server allows any role
-- to signal a non-superuser session whose role it has the privileges of, its own included.
SET ROLE cc_cmd_reader;
SELECT is(
    (SELECT action FROM connection_cause_command(:priv_pid, '0 seconds', '0 seconds')),
    'terminate',
    'a role without pg_signal_backend gets the command for its own idle session'
);
SELECT is(
    (SELECT action FROM connection_cause_command(:super_pid, '0 seconds', '0 seconds')),
    'none',
    'a role without pg_read_all_stats cannot see a superuser''s session and gets no command'
);
RESET ROLE;

SET ROLE cc_cmd_watch;
SELECT is(
    (SELECT action FROM connection_cause_command(:priv_pid, '0 seconds', '0 seconds')),
    'none',
    'a role that can see but not signal another role''s session gets no command'
);
SELECT ok(
    (SELECT detail LIKE '%needs the privileges of role cc_cmd_reader%pg_signal_backend%'
       FROM connection_cause_command(:priv_pid, '0 seconds', '0 seconds')),
    'and the detail names the two ways the server would allow it'
);
RESET ROLE;

SET ROLE cc_cmd_ops;
SELECT is(
    (SELECT action FROM connection_cause_command(:priv_pid, '0 seconds', '0 seconds')),
    'terminate',
    'pg_signal_backend gets the command for another non-superuser session'
);
SELECT is(
    (SELECT action FROM connection_cause_command(:super_pid, '0 seconds', '0 seconds')),
    'none',
    'pg_signal_backend gets no command for a superuser session'
);
SELECT ok(
    (SELECT detail LIKE '%superuser''s session%only a superuser%'
       FROM connection_cause_command(:super_pid, '0 seconds', '0 seconds')),
    'and the detail says only a superuser may signal it'
);
RESET ROLE;

-- The server agrees with both answers.
SET ROLE cc_cmd_watch;
SELECT throws_ok(
    format('SELECT pg_terminate_backend(%s)', :priv_pid),
    '42501',
    NULL,
    'the server refuses the role that got no command'
);
RESET ROLE;
SET ROLE cc_cmd_reader;
SELECT ok(
    pg_terminate_backend(:own_pid),
    'the server lets the role end its own session, as the printed command said'
);
RESET ROLE;

SELECT dblink_cancel_query('cc_cmd_active');
SELECT dblink_disconnect('cc_cmd_idle');
SELECT dblink_disconnect('cc_cmd_active');
SELECT dblink_disconnect('cc_cmd_tx');
SELECT dblink_disconnect('cc_cmd_priv');
SELECT dblink_disconnect('cc_cmd_own');

DROP TABLE IF EXISTS pg_temp.cc_cmd_pids;

SELECT * FROM finish();
ROLLBACK;

DO $do$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['cc_cmd_reader', 'cc_cmd_watch', 'cc_cmd_ops'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
        END IF;
    END LOOP;
END
$do$;
DROP ROLE IF EXISTS cc_cmd_reader;
DROP ROLE IF EXISTS cc_cmd_watch;
DROP ROLE IF EXISTS cc_cmd_ops;
