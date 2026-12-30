-- Test-only pg_bloat_cause 0.7.2: the documented bloat_cause_holder() shape. It names the pid in the
-- cc_test.holder_pid setting as a session holder, and always one standby slot holder that the reader
-- must skip.
CREATE FUNCTION @extschema@.bloat_cause_holder(min_holder_age interval DEFAULT interval '1 minute',
                                               min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (
  kind text, pid int, gid text, slot_name name, application_name text, state text, who text,
  since timestamptz, xid_age integer
)
LANGUAGE sql STABLE
AS $$
  SELECT 'session', nullif(current_setting('cc_test.holder_pid', true), '')::int, NULL::text, NULL::name,
         'cc_holder_app', 'idle in transaction', 'session', now() - interval '5 minutes', 5000
   WHERE nullif(current_setting('cc_test.holder_pid', true), '') IS NOT NULL
  UNION ALL
  SELECT 'standby', NULL, NULL, 'cc_slot'::name, NULL, NULL, 'standby', now(), 100
$$;
REVOKE EXECUTE ON FUNCTION @extschema@.bloat_cause_holder(interval, bigint) FROM PUBLIC;
