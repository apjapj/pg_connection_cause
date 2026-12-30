-- Test-only pg_limit_runway 0.7.0rc1: a candidate of the minimum version is older than it.
CREATE FUNCTION @extschema@.limit_runway_findings(min_used numeric DEFAULT 0.5,
                                                  date_window interval DEFAULT interval '30 days')
RETURNS TABLE (kind text) LANGUAGE sql AS $$ SELECT 'connections'::text $$;
