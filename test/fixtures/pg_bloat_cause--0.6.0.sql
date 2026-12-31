-- Test-only pg_bloat_cause 0.6.0: older than the 0.7.0 the reader needs.
CREATE FUNCTION @extschema@.bloat_cause_holder(min_holder_age interval DEFAULT interval '1 minute',
                                               min_standby_xid_gap bigint DEFAULT 1000)
RETURNS TABLE (kind text, pid int) LANGUAGE sql AS $$ SELECT 'session'::text, 1 $$;
