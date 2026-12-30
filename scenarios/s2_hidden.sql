\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS dblink;

DROP ROLE IF EXISTS cc_scenario_reader;
CREATE ROLE cc_scenario_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause() TO cc_scenario_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_text() TO cc_scenario_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_sessions(name, name, text, text) TO cc_scenario_reader;

SELECT dblink_connect('cc_s2_idle', format('dbname=%s application_name=cc_s2_idle', current_database()));

SET ROLE cc_scenario_reader;
\echo '--- as a role without pg_read_all_stats ---'
SELECT rank, role_name, database_name, application_name, state, connections,
       unattributed_rows, certainty, unknowns
  FROM connection_cause()
 ORDER BY rank NULLS LAST;
\echo '--- text ---'
SELECT * FROM connection_cause_text();
\echo '--- pids for the not-established group ---'
SELECT count(pid) AS pids, count(*) FILTER (WHERE certainty = 'not established') AS hidden_count_rows
  FROM connection_cause_sessions(NULL::name, NULL::name, NULL::text,
                                 'not established'::text);
RESET ROLE;

SELECT dblink_disconnect('cc_s2_idle');
DROP OWNED BY cc_scenario_reader;
DROP ROLE cc_scenario_reader;
