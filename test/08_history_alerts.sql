-- 08_history_alerts.sql: the 0.2.0 sampler, history, at-a-moment reader, trend, prune and alerts.
--
-- The sampler runs live against dblink sessions under a test role. The alert rungs need a holder with
-- a quarter of max_connections, which a test server cannot hold beside the other tests, so those
-- cases write sample rows directly with fixed times and values; the alert functions read only the
-- latest sample, so they cannot tell the difference. The payloads are the real NOTIFYs, captured by a
-- listening dblink session. Runs in autocommit so that each NOTIFY is delivered. The extension tables
-- are emptied before and after.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_hist_app') THEN
        EXECUTE 'DROP OWNED BY cc_hist_app';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cc_hist_reader') THEN
        EXECUTE 'DROP OWNED BY cc_hist_reader';
    END IF;
    BEGIN PERFORM dblink_disconnect('cc_listen'); EXCEPTION WHEN OTHERS THEN NULL; END;
END
$do$;
DROP ROLE IF EXISTS cc_hist_app;
DROP ROLE IF EXISTS cc_hist_reader;
CREATE ROLE cc_hist_app LOGIN;
CREATE ROLE cc_hist_reader;

SELECT plan(44);

DELETE FROM public.connection_cause_alert;
DELETE FROM public.connection_cause_snapshot;

-- 1. A live sample: three idle sessions and one idle in transaction under one application.
SELECT dblink_connect('cc_h1', format('dbname=%s user=cc_hist_app application_name=cc_hist_batch', current_database()));
SELECT dblink_connect('cc_h2', format('dbname=%s user=cc_hist_app application_name=cc_hist_batch', current_database()));
SELECT dblink_connect('cc_h3', format('dbname=%s user=cc_hist_app application_name=cc_hist_batch', current_database()));
SELECT dblink_connect('cc_h4', format('dbname=%s user=cc_hist_app application_name=cc_hist_batch', current_database()));
SELECT dblink_exec('cc_h4', 'BEGIN');
SELECT dblink_exec('cc_h4', 'SET LOCAL statement_timeout = 0');

CREATE TEMP TABLE s1 AS SELECT * FROM public.connection_cause_sample('2020-01-01 03:00+00');
SELECT is((SELECT gaps FROM s1), '{}'::text[], 'a superuser sample records no gap');
SELECT is(
    (SELECT connections FROM public.connection_cause_history
      WHERE sampled_at = '2020-01-01 03:00+00' AND role_name = 'cc_hist_app'
        AND application_name = 'cc_hist_batch' AND state = 'idle'),
    3::bigint, 'the three idle sessions are one history row');
SELECT is(
    (SELECT connections FROM public.connection_cause_history
      WHERE sampled_at = '2020-01-01 03:00+00' AND role_name = 'cc_hist_app'
        AND state = 'idle in transaction'),
    1::bigint, 'the open transaction is its own row');
SELECT ok(
    (SELECT oldest_xact_age IS NOT NULL FROM public.connection_cause_history
      WHERE sampled_at = '2020-01-01 03:00+00' AND role_name = 'cc_hist_app'
        AND state = 'idle in transaction'),
    'the idle-in-transaction row keeps its transaction age');
SELECT is(
    (SELECT sum(connections) FROM public.connection_cause_history
      WHERE sampled_at = '2020-01-01 03:00+00' AND role_name = current_user AND state = 'active'
        AND application_name = coalesce(nullif(current_setting('application_name'), ''), 'no application_name')),
    NULL::numeric, 'the sampling session itself is left out');
SELECT is(
    (SELECT client_sessions FROM public.connection_cause_snapshot WHERE sampled_at = '2020-01-01 03:00+00'),
    (SELECT sum(connections) FROM public.connection_cause_history WHERE sampled_at = '2020-01-01 03:00+00')::bigint,
    'the snapshot total is the sum of the history rows');
SELECT is(
    (SELECT server_limit FROM public.connection_cause_snapshot WHERE sampled_at = '2020-01-01 03:00+00'),
    current_setting('max_connections')::int - current_setting('superuser_reserved_connections')::int
      - coalesce(nullif(current_setting('reserved_connections', true), '')::int, 0),
    'the server limit is max_connections less both reserves');
SELECT is(
    (SELECT array_agg(column_name::text ORDER BY column_name::text)
       FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'connection_cause_history'),
    ARRAY['application_name', 'connections', 'database_name', 'oldest_age', 'oldest_xact_age',
          'role_name', 'sampled_at', 'state'],
    'the history stores names, counts and ages only: no pid, query text or address');
SELECT throws_ok(
    $$SELECT * FROM public.connection_cause_sample('2020-01-01 03:00+00')$$,
    '23505', NULL, 'a second sample at the same instant is refused');

-- 2. Who held the slots at 03:10? The nearest earlier sample answers, within the allowed gap.
SELECT is(
    (SELECT connections FROM public.connection_cause_at('2020-01-01 03:10+00')
      WHERE role_name = 'cc_hist_app' AND state = 'idle'),
    3::bigint, 'connection_cause_at reads the sample taken ten minutes before');
SELECT is(
    (SELECT sample_gap FROM public.connection_cause_at('2020-01-01 03:10+00') LIMIT 1),
    interval '10 minutes', 'and says how far before the moment it was taken');
SELECT is(
    (SELECT certainty FROM public.connection_cause_at('2020-01-01 04:00+00')),
    'not established', 'a moment an hour after the last sample is not established');
SELECT is(
    (SELECT certainty FROM public.connection_cause_at('2019-12-31 00:00+00')),
    'not established', 'a moment before the first sample is not established');
SELECT is(
    (SELECT certainty FROM public.connection_cause_at('2020-01-01 04:00+00', '2 hours')
      WHERE role_name = 'cc_hist_app' AND state = 'idle'),
    'measured', 'a wider allowed gap reaches the earlier sample');

SELECT dblink_exec('cc_h4', 'COMMIT');
SELECT dblink_disconnect('cc_h3');
-- A disconnect is asynchronous: wait until the backend has left pg_stat_activity.
DO $do$
BEGIN
    FOR i IN 1..100 LOOP
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN (SELECT count(*) FROM pg_stat_activity WHERE application_name = 'cc_hist_batch') = 3;
        PERFORM pg_sleep(0.05);
    END LOOP;
END
$do$;
SELECT * FROM public.connection_cause_sample('2020-01-01 03:05+00');
SELECT is(
    (SELECT samples_present || '/' || peak_connections || '/' || latest_connections
       FROM public.connection_cause_trend('1000 years')
      WHERE role_name = 'cc_hist_app' AND application_name = 'cc_hist_batch'),
    '2/4/3', 'the trend shows both samples, the peak of 4 and the latest 3');
SELECT is(
    (SELECT peak_at FROM public.connection_cause_trend('1000 years')
      WHERE role_name = 'cc_hist_app' AND application_name = 'cc_hist_batch'),
    '2020-01-01 03:00+00'::timestamptz, 'and when the peak was');

SELECT dblink_disconnect('cc_h1');
SELECT dblink_disconnect('cc_h2');
SELECT dblink_disconnect('cc_h4');

-- 3. Grants: closed to PUBLIC, readable when granted.
SET ROLE cc_hist_reader;
SELECT throws_ok($$SELECT * FROM public.connection_cause_history$$, '42501', NULL,
    'the history is closed to a role without a grant');
SELECT throws_ok($$SELECT * FROM public.connection_cause_at(now())$$, '42501', NULL,
    'and so is the reader');
RESET ROLE;
GRANT SELECT ON public.connection_cause_snapshot, public.connection_cause_history TO cc_hist_reader;
GRANT EXECUTE ON FUNCTION public.connection_cause_at(timestamptz, interval) TO cc_hist_reader;
SET ROLE cc_hist_reader;
SELECT is(
    (SELECT connections FROM public.connection_cause_at('2020-01-01 03:01+00')
      WHERE role_name = 'cc_hist_app' AND state = 'idle'),
    3::bigint, 'a granted reader reads the past moment');
RESET ROLE;

SELECT throws_ok($$SELECT * FROM public.connection_cause_prune('-1 day')$$, '22023', NULL,
    'a negative prune interval is refused');
SELECT is((SELECT snapshots FROM public.connection_cause_prune('0')), 2::bigint,
    'prune removes the samples older than the interval');
SELECT is((SELECT count(*) FROM public.connection_cause_history), 0::bigint,
    'their history goes with them');

-- 4. Synthetic samples for the alert rules. Server limit 100: the rungs are 25, 50, 75 and 90.
CREATE FUNCTION pg_temp.snap(p_at timestamptz, p_hidden bigint DEFAULT 0)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.connection_cause_snapshot (sampled_at, max_connections, superuser_reserved,
        reserved, server_limit, client_sessions, unattributed_rows, gaps)
    VALUES (p_at, 103, 3, 0, 100, 0, p_hidden,
            CASE WHEN p_hidden > 0 THEN ARRAY['rows could not be attributed'] ELSE '{}' END);
$$;
CREATE FUNCTION pg_temp.held(p_at timestamptz, p_app text, p_state text, p_n bigint)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.connection_cause_history (sampled_at, role_name, database_name,
        application_name, state, connections, oldest_age)
    VALUES (p_at, 'app_role', 'app_db', p_app, p_state, p_n, interval '1 hour');
$$;

SELECT dblink_connect('cc_listen', 'dbname=' || current_database());
SELECT dblink_exec('cc_listen', 'LISTEN connection_cause');
CREATE TEMP TABLE cc_payloads (notify_name text, be_pid integer, extra text);
CREATE FUNCTION pg_temp.collect(p_event text, p_app text, p_level integer) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    v jsonb;
BEGIN
    FOR i IN 1..100 LOOP
        INSERT INTO cc_payloads SELECT * FROM dblink_get_notify('cc_listen');
        SELECT extra::jsonb INTO v FROM cc_payloads
         WHERE extra::jsonb ->> 'event' = p_event AND extra::jsonb ->> 'application_name' = p_app
           AND (extra::jsonb ->> 'level')::integer = p_level
         LIMIT 1;
        EXIT WHEN v IS NOT NULL;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RETURN v;
END $$;

SELECT is(public.connection_cause_notify(), 0::bigint, 'no sample yet: nothing is sent');

-- S1: 'web' holds 24, just under the onset.
SELECT pg_temp.snap('2031-01-01 00:00+00');
SELECT pg_temp.held('2031-01-01 00:00+00', 'web', 'idle', 20);
SELECT pg_temp.held('2031-01-01 00:00+00', 'web', 'active', 4);
SELECT is(public.connection_cause_notify(), 0::bigint, 'a holder under 25 percent sends nothing');

-- S2: 'web' 30 across states (idle 20, idle in transaction 6, active 4): onset.
SELECT pg_temp.snap('2031-01-01 00:01+00');
SELECT pg_temp.held('2031-01-01 00:01+00', 'web', 'idle', 20);
SELECT pg_temp.held('2031-01-01 00:01+00', 'web', 'idle in transaction', 6);
SELECT pg_temp.held('2031-01-01 00:01+00', 'web', 'active', 4);
SELECT is(public.connection_cause_notify(), 1::bigint, 'a holder at 30 percent sends one onset');
SELECT is(public.connection_cause_notify(), 0::bigint, 'the same sample sends nothing twice');
CREATE TEMP TABLE p_on AS SELECT pg_temp.collect('alerting', 'web', 1) AS p;
SELECT ok((SELECT p ?& ARRAY['tool', 'channel', 'event', 'subject', 'sampled_at'] FROM p_on),
    'the onset has the five family keys');
SELECT is((SELECT p ->> 'tool' || '/' || (p ->> 'channel') FROM p_on), 'pg_connection_cause/connection_cause',
    'tool and channel name the extension and its channel');
SELECT ok((SELECT p ? 'previous_level' AND p -> 'previous_level' = 'null'::jsonb FROM p_on),
    'an onset carries previous_level as null');
SELECT is((SELECT p ->> 'subject' FROM p_on), 'connections held by role app_role, database app_db, application web',
    'the subject names the holder');
SELECT is((SELECT (p ->> 'connections') || '/' || (p ->> 'idle') || '/' || (p ->> 'idle_in_transaction') || '/' || (p ->> 'active') FROM p_on),
    '30/20/6/4', 'the onset carries the count and its split by state');
SELECT is((SELECT (p ->> 'share_of_limit')::numeric FROM p_on), 0.300::numeric,
    'and the share of the server limit');
SELECT ok((SELECT NOT (p ?| ARRAY['query', 'pid', 'client_addr']) FROM p_on),
    'no query text, pid or client address is sent');

-- S3: 45: higher, same rung. S4: 55: the 50 percent rung, one escalation.
SELECT pg_temp.snap('2031-01-01 00:02+00');
SELECT pg_temp.held('2031-01-01 00:02+00', 'web', 'idle', 45);
SELECT is(public.connection_cause_notify(), 0::bigint, 'growth within a rung sends nothing');
SELECT is((SELECT peak_value FROM public.connection_cause_alert), 45::bigint, 'the peak is kept between notifications');
SELECT pg_temp.snap('2031-01-01 00:03+00');
SELECT pg_temp.held('2031-01-01 00:03+00', 'web', 'idle', 55);
SELECT is(public.connection_cause_notify(), 1::bigint, 'the 50 percent rung escalates once');
CREATE TEMP TABLE p_up AS SELECT pg_temp.collect('alerting', 'web', 2) AS p;
SELECT is((SELECT (p ->> 'previous_level')::int FROM p_up), 1, 'the escalation names the level it replaced');

-- S5: a sample with unattributed rows and 'web' gone: nothing clears.
SELECT pg_temp.snap('2031-01-01 00:04+00', 12);
SELECT is(public.connection_cause_notify_resolved(), 0::bigint, 'a sample with hidden rows clears nothing');

-- S6: 'web' at 20 (under 25, over 12.5): still standing.
SELECT pg_temp.snap('2031-01-01 00:05+00');
SELECT pg_temp.held('2031-01-01 00:05+00', 'web', 'idle', 20);
SELECT is(public.connection_cause_notify_resolved(), 0::bigint, 'a holder between 12.5 and 25 percent stays standing');

-- S7: 'web' at 10: clears once.
SELECT pg_temp.snap('2031-01-01 00:06+00');
SELECT pg_temp.held('2031-01-01 00:06+00', 'web', 'idle', 10);
SELECT is(public.connection_cause_notify_resolved(), 1::bigint, 'under 12.5 percent the alert clears');
SELECT is(public.connection_cause_notify_resolved(), 0::bigint, 'a clear is sent once');
CREATE TEMP TABLE p_clr AS SELECT pg_temp.collect('cleared', 'web', 2) AS p;
SELECT ok((SELECT NOT (p ? 'previous_level') FROM p_clr), 'the cleared payload omits previous_level');
SELECT is((SELECT (p ->> 'peak_value')::bigint FROM p_clr), 55::bigint, 'and carries the peak reached');

SELECT is(public.connection_cause_rung(4, 10), NULL::numeric, 'under 5 sessions never alerts, whatever the share');

SELECT dblink_disconnect('cc_listen');
DELETE FROM public.connection_cause_alert;
DELETE FROM public.connection_cause_snapshot;

SELECT * FROM finish();

DROP OWNED BY cc_hist_reader;
DROP OWNED BY cc_hist_app;
DROP ROLE IF EXISTS cc_hist_reader;
DROP ROLE IF EXISTS cc_hist_app;
