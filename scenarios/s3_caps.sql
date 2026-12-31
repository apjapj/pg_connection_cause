\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS dblink;

DROP ROLE IF EXISTS cc_scenario_role;
CREATE ROLE cc_scenario_role LOGIN CONNECTION LIMIT 3;

SELECT dblink_connect('cc_s3_role', format('dbname=%s user=cc_scenario_role application_name=cc_s3_role', current_database()));

\echo '--- a role cap, not a headroom ---'
SELECT rank, role_name, application_name, state, connections,
       unattributed_rows, server_limit, role_limit, database_limit,
       certainty, unknowns
  FROM connection_cause()
 WHERE application_name = 'cc_s3_role';

SELECT dblink_disconnect('cc_s3_role');
DROP ROLE cc_scenario_role;
