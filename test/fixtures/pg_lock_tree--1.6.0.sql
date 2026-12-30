-- Test-only pg_lock_tree 1.6.0: the documented lock_tree_roots() shape. It returns one root whose pid
-- comes from the cc_test.root_pid setting, or nothing when that is unset, and carries query text that
-- the reader must never pass on.
CREATE FUNCTION @extschema@.lock_tree_roots()
RETURNS TABLE (
  root_pid int, root_object text, state text, usename text, datname text, application_name text,
  xact_age interval, state_age interval, blocked_sessions bigint, max_depth int,
  longest_wait interval, query text, suggested_action text
)
LANGUAGE sql STABLE
AS $$
  SELECT nullif(current_setting('cc_test.root_pid', true), '')::int, NULL::text,
         'idle in transaction', 'cc_batch', 'appdb', 'cc_batch_app',
         interval '12 minutes', interval '11 minutes', 3::bigint, 1, interval '10 minutes',
         'UPDATE secret_table SET hidden_marker = 1', 'SELECT pg_terminate_backend(1)'
   WHERE nullif(current_setting('cc_test.root_pid', true), '') IS NOT NULL
$$;
REVOKE EXECUTE ON FUNCTION @extschema@.lock_tree_roots() FROM PUBLIC;
