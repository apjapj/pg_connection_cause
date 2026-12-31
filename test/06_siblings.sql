-- 06_siblings.sql: the three optional siblings, using test-only fixtures of pg_limit_runway,
-- pg_lock_tree and pg_bloat_cause from test/fixtures. Each reader must say "not installed", "not
-- supported" or "not established" instead of a value it could not read, and the basic rows must be
-- the same with and without the siblings.
--
-- The fixture cases need the test-only versions, which CI's make install (or ci/repo-hooks.sh)
-- places. Where a real sibling is available instead (a family run), or none at all (a plain install
-- from the release archive), the cases for that sibling are skipped.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_sib_reader') THEN
        EXECUTE 'DROP OWNED BY cc_sib_reader';
    END IF;
END
$do$;
DROP ROLE IF EXISTS cc_sib_reader;
CREATE ROLE cc_sib_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_limits() TO cc_sib_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_blockers() TO cc_sib_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_vacuum_holders() TO cc_sib_reader;

SELECT coalesce((SELECT comment LIKE 'Test-only%' FROM pg_available_extensions WHERE name = 'pg_limit_runway'), false)
         AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_limit_runway') AS runway_fixture,
       coalesce((SELECT comment LIKE 'Test-only%' FROM pg_available_extensions WHERE name = 'pg_lock_tree'), false)
         AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_lock_tree') AS lock_fixture,
       coalesce((SELECT comment LIKE 'Test-only%' FROM pg_available_extensions WHERE name = 'pg_bloat_cause'), false)
         AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_bloat_cause') AS bloat_fixture \gset

SELECT dblink_connect('cc_sib_tx', format('dbname=%s application_name=cc_sib_tx_app', current_database()));
SELECT dblink_exec('cc_sib_tx', 'BEGIN');
SELECT x FROM dblink('cc_sib_tx', 'SELECT txid_current()') AS t(x bigint);
SELECT dblink_connect('cc_sib_idle', format('dbname=%s application_name=cc_sib_idle_app', current_database()));

BEGIN;

SELECT plan(20);

DO $do$
BEGIN
    FOR attempt IN 1..300 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE application_name = 'cc_sib_tx_app' AND state = 'idle in transaction');
        PERFORM pg_sleep(0.1);
    END LOOP;
END
$do$;
SELECT pg_stat_clear_snapshot();
SELECT pid AS tx_pid FROM pg_stat_activity WHERE application_name = 'cc_sib_tx_app' \gset
SELECT pid AS idle_pid FROM pg_stat_activity WHERE application_name = 'cc_sib_idle_app' \gset

-- The basic rows before any sibling: what a group is and what the tool says about it, without ages.
CREATE TEMP TABLE cc_sib_basic_before AS
SELECT rank, role_name, database_name, application_name, state, connections, unattributed_rows,
       release_timeout, release_timeout_setting, release_timeout_source, certainty, unknowns
  FROM connection_cause();

-- ---------------------------------------------------------------- pg_limit_runway
\if :runway_fixture
SELECT is(
    (SELECT limit_state || '/' || certainty FROM connection_cause_limits()),
    'not installed/not installed',
    'without pg_limit_runway the headroom reader says not installed'
);
CREATE EXTENSION pg_limit_runway VERSION '0.6.0';
SELECT is(
    (SELECT limit_state FROM connection_cause_limits()),
    'not supported',
    'pg_limit_runway older than 0.7.0 is not supported'
);
DROP EXTENSION pg_limit_runway;
CREATE EXTENSION pg_limit_runway VERSION '0.7.0rc1';
SELECT is(
    (SELECT limit_state FROM connection_cause_limits()),
    'not supported',
    'a release candidate of the minimum version is not supported'
);
DROP EXTENSION pg_limit_runway;
CREATE EXTENSION pg_limit_runway VERSION '0.7.3';
SELECT ok(
    (SELECT count(*) = 2
            AND bool_and(limit_source = 'pg_limit_runway 0.7.3' AND certainty = 'measured'
                         AND value_basis = 'current')
            AND bool_or(object = 'server' AND headroom = 17 AND limit_state = 'current, not a peak')
            AND bool_or(object = 'role "app"' AND headroom = 0 AND limit_state = 'full')
       FROM connection_cause_limits()),
    'pg_limit_runway 0.7.3: the connection findings with their headroom, and no other kind'
);
DROP EXTENSION pg_limit_runway;
CREATE EXTENSION pg_limit_runway VERSION '0.8.0';
SELECT ok(
    (SELECT bool_or(object = 'server' AND value_basis = 'peak' AND current_value = 90 AND headroom = 7
                    AND detail LIKE '%the value is the sampled peak, not the count now%')
            AND bool_or(object = 'database "app"' AND value_basis = 'current' AND headroom = 8)
       FROM connection_cause_limits()),
    'pg_limit_runway 0.8.0: a peak row is marked as the sampled peak; a current row as the count now'
);
SET ROLE cc_sib_reader;
SELECT ok(
    (SELECT limit_state = 'not established' AND detail LIKE '%no EXECUTE on limit_runway_findings%'
       FROM connection_cause_limits()),
    'a caller without EXECUTE on the sibling function gets not established'
);
RESET ROLE;
\else
SELECT skip('the test-only pg_limit_runway fixture is not available', 6);
\endif

-- ---------------------------------------------------------------- pg_lock_tree
\if :lock_fixture
SELECT is(
    (SELECT state FROM connection_cause_blockers()),
    'not installed',
    'without pg_lock_tree the blocker reader says not installed'
);
CREATE EXTENSION pg_lock_tree VERSION '1.5.2';
SELECT is(
    (SELECT state FROM connection_cause_blockers()),
    'not supported',
    'pg_lock_tree older than 1.5.3 is not supported'
);
DROP EXTENSION pg_lock_tree;
CREATE EXTENSION pg_lock_tree VERSION '1.6.0';
SELECT is(
    (SELECT count(*) FROM connection_cause_blockers()),
    0::bigint,
    'with nothing waiting the blocker reader returns no rows'
);
SELECT set_config('cc_test.root_pid', '4321', true);
SELECT ok(
    (SELECT root_pid = 4321 AND blocked_sessions = 3 AND application_name = 'cc_batch_app'
            AND blocker_source = 'pg_lock_tree 1.6.0' AND certainty = 'measured' AND holds_connection
            AND detail = 'pid 4321 blocks 3 sessions'
       FROM connection_cause_blockers()),
    'pg_lock_tree 1.6.0: the root blocker and how many sessions queue behind it'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM connection_cause_blockers() b WHERE b::text LIKE '%hidden_marker%'),
    'the blocker reader never passes on the query text the sibling returns'
);
SELECT set_config('cc_test.root_pid', :'tx_pid', true);
SELECT ok(
    (SELECT detail LIKE '%pg_lock_tree 1.6.0 names this session as a root blocker: 3 sessions queued behind it, longest wait 00:10:00%'
       FROM connection_cause_command(:tx_pid, '5 minutes', '0 seconds')),
    'the Act command names a session that pg_lock_tree reports as a root blocker'
);
SELECT set_config('cc_test.root_pid', :'idle_pid', true);
SELECT ok(
    (SELECT detail NOT LIKE '%root blocker%'
       FROM connection_cause_command(:tx_pid, '5 minutes', '0 seconds')),
    'a session that is not the root gets no root-blocker note'
);
SELECT set_config('cc_test.root_pid', '', true);
SET ROLE cc_sib_reader;
SELECT is(
    (SELECT state FROM connection_cause_blockers()),
    'not established',
    'a caller without EXECUTE on lock_tree_roots() gets not established'
);
RESET ROLE;
\else
SELECT skip('the test-only pg_lock_tree fixture is not available', 8);
\endif

-- ---------------------------------------------------------------- pg_bloat_cause
\if :bloat_fixture
SELECT is(
    (SELECT sibling_state FROM connection_cause_vacuum_holders()),
    'not installed',
    'without pg_bloat_cause the vacuum-holder reader says not installed'
);
CREATE EXTENSION pg_bloat_cause VERSION '0.6.0';
SELECT is(
    (SELECT sibling_state FROM connection_cause_vacuum_holders()),
    'not supported',
    'pg_bloat_cause older than 0.7.0 is not supported'
);
DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.7.2';
SELECT set_config('cc_test.holder_pid', :'tx_pid', true);
SELECT is(
    (SELECT array_agg(pid) FROM connection_cause_vacuum_holders()),
    ARRAY[:tx_pid],
    'pg_bloat_cause 0.7.2: only the session holder is returned, not the standby slot'
);
SELECT ok(
    (SELECT action = 'terminate' AND detail LIKE '%names this session as holding back vacuum, so ending it also lets vacuum clean up'
       FROM connection_cause_command(:tx_pid, '5 minutes', '0 seconds')),
    'the terminate detail says ending the transaction also frees vacuum'
);
SELECT set_config('cc_test.holder_pid', :'idle_pid', true);
SELECT ok(
    (SELECT detail NOT LIKE '%holding back vacuum%'
       FROM connection_cause_command(:tx_pid, '5 minutes', '0 seconds')),
    'a session the sibling does not name gets no vacuum note'
);
\else
SELECT skip('the test-only pg_bloat_cause fixture is not available', 5);
\endif

-- ---------------------------------------------------------------- unchanged basic rows
SELECT set_config('cc_test.holder_pid', '', true);
SELECT is_empty(
    $$ SELECT rank, role_name, database_name, application_name, state, connections, unattributed_rows,
              release_timeout, release_timeout_setting, release_timeout_source, certainty, unknowns
         FROM connection_cause()
       EXCEPT
       SELECT * FROM cc_sib_basic_before $$,
    'the basic rows are the same with the siblings installed'
);

SELECT * FROM finish();
ROLLBACK;

SELECT dblink_disconnect('cc_sib_tx');
SELECT dblink_disconnect('cc_sib_idle');
DROP OWNED BY cc_sib_reader;
DROP ROLE IF EXISTS cc_sib_reader;
