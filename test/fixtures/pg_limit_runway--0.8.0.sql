-- Test-only pg_limit_runway 0.8.0: with samples, a connection row whose state is 'peak' carries the
-- sampled peak in current_value; 'full' and 'current, not a peak' rows carry the count now.
CREATE FUNCTION @extschema@.limit_runway_findings(min_used numeric DEFAULT 0.5,
                                                  date_window interval DEFAULT interval '30 days')
RETURNS TABLE (
  rank_class int, rank_label text, kind text, object text, current_value numeric,
  limit_value numeric, used_fraction numeric, until_date timestamptz, state text, detail text,
  "then" text[], unknowns text[], from_date timestamptz
)
LANGUAGE sql STABLE
AS $$
  SELECT 4, 'peak', 'connections', 'server', 90::numeric, 97::numeric, 0.9278, NULL::timestamptz,
         'peak', 'peak of 90 of 97 connections for ordinary roles in the sampled window', '{}'::text[], '{}'::text[], NULL::timestamptz
  UNION ALL
  SELECT 4, 'peak', 'connections', 'database "app"', 12, 20, 0.6, NULL,
         'current, not a peak', '12 of 20 connections in use', '{}', '{}', NULL
$$;
REVOKE EXECUTE ON FUNCTION @extschema@.limit_runway_findings(numeric, interval) FROM PUBLIC;
