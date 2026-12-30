-- 03_limits.sql: cap context at the limit, a second database and the database-bound cross-check.
-- dblink is a test fixture only. The database and roles are created outside the transaction because
-- CREATE DATABASE cannot run inside one and dblink opens separate backends.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DROP DATABASE IF EXISTS cc_test_db;
DROP ROLE IF EXISTS cc_test_db_role;
DROP ROLE IF EXISTS cc_test_role;
CREATE ROLE cc_test_role LOGIN CONNECTION LIMIT 1;
CREATE ROLE cc_test_db_role LOGIN;
CREATE DATABASE cc_test_db CONNECTION LIMIT 1;

BEGIN;

SELECT plan(6);

CREATE FUNCTION pg_temp.cc_connection_error(connstr text) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
    detail text;
BEGIN
    PERFORM dblink_connect('cc_limit_probe', connstr);
    PERFORM dblink_disconnect('cc_limit_probe');
    RETURN 'connected';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS detail = PG_EXCEPTION_DETAIL;
    RETURN coalesce(detail, SQLERRM);
END
$fn$;

SELECT dblink_connect('cc_role', format('dbname=%s user=cc_test_role application_name=cc_role_app', current_database()));
SELECT dblink_connect('cc_db', 'dbname=cc_test_db user=cc_test_db_role application_name=cc_db_app');

SELECT ok(
    (SELECT connections = role_limit AND role_limit = 1
       FROM connection_cause()
      WHERE application_name = 'cc_role_app'),
    'a non-superuser role at its own connection limit is reported as context'
);

SELECT ok(
    pg_temp.cc_connection_error(
        format('dbname=%s user=cc_test_role application_name=cc_role_extra',
               current_database()))
      LIKE '%too many connections for role%',
    'the server refuses a second connection for the role at its limit'
);

SELECT ok(
    (SELECT connections = database_limit AND database_limit = 1
       FROM connection_cause()
      WHERE application_name = 'cc_db_app'),
    'a non-superuser session at its database connection limit is reported as context'
);

SELECT ok(
    pg_temp.cc_connection_error(
        'dbname=cc_test_db user=cc_test_db_role application_name=cc_db_extra')
      LIKE '%too many connections for database%',
    'the server refuses a second connection for the database at its limit'
);

SELECT is(
    (SELECT count(DISTINCT database_name)
       FROM connection_cause()
      WHERE role_name IS NOT NULL),
    2::bigint,
    'sessions in two databases are grouped separately'
);

SELECT is(
    (SELECT count(*)
       FROM connection_cause()
      WHERE certainty = 'not established'
        AND state = 'not established'
        AND unknowns[1] LIKE 'pg_stat_database.numbackends%'),
    0::bigint,
    'the cross-check compares the visible database-bound backends'
);

SELECT dblink_disconnect('cc_role');
SELECT dblink_disconnect('cc_db');

SELECT * FROM finish();
ROLLBACK;

DROP DATABASE IF EXISTS cc_test_db;
DROP ROLE IF EXISTS cc_test_db_role;
DROP ROLE IF EXISTS cc_test_role;
