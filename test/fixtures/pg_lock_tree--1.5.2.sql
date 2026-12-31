-- Test-only pg_lock_tree 1.5.2: older than the 1.5.3 the reader needs.
CREATE FUNCTION @extschema@.lock_tree_roots() RETURNS TABLE (root_pid int) LANGUAGE sql AS $$ SELECT 1 $$;
