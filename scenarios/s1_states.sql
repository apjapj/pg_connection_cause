\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS dblink;

SELECT dblink_connect('cc_s1_idle', format('dbname=%s application_name=cc_s1_idle', current_database()));
SELECT dblink_connect('cc_s1_tx', format('dbname=%s application_name=cc_s1_tx', current_database()));
SELECT dblink_connect('cc_s1_active', format('dbname=%s application_name=cc_s1_active', current_database()));
SELECT dblink_exec('cc_s1_tx', 'BEGIN');
SELECT dblink_send_query('cc_s1_active', 'SELECT pg_sleep(30)');

DO $do$
DECLARE
    i int;
BEGIN
    FOR i IN 1..100 LOOP
        EXIT WHEN dblink_is_busy('cc_s1_active') = 1;
        PERFORM pg_sleep(0.05);
    END LOOP;
END
$do$;

\echo '--- ranked holders ---'
SELECT rank, role_name, database_name, application_name, state, connections,
       unattributed_rows, oldest_age, oldest_xact_age, certainty, unknowns
  FROM connection_cause()
 ORDER BY rank NULLS LAST;

\echo '--- text ---'
SELECT * FROM connection_cause_text();

SELECT dblink_cancel_query('cc_s1_active');
SELECT dblink_disconnect('cc_s1_idle');
SELECT dblink_disconnect('cc_s1_tx');
SELECT dblink_disconnect('cc_s1_active');
