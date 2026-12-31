-- Test-only pg_limit_runway 0.7.3: the documented limit_runway_findings() shape, with fixed rows.
-- One server connection row, one role row and one finding of another kind that the reader must skip.
CREATE FUNCTION @extschema@.limit_runway_findings(min_used numeric DEFAULT 0.5,
                                                  date_window interval DEFAULT interval '30 days')
RETURNS TABLE (
  rank_class int, rank_label text, kind text, object text, current_value numeric,
  limit_value numeric, used_fraction numeric, until_date timestamptz, state text, detail text,
  "then" text[], unknowns text[], from_date timestamptz
)
LANGUAGE sql STABLE
AS $$
  SELECT 4, 'peak', 'connections', 'server', 80::numeric, 97::numeric, 0.8247, NULL::timestamptz,
         'current, not a peak', '80 of 97 connections for ordinary roles in use', '{}'::text[], '{}'::text[], NULL::timestamptz
  UNION ALL
  SELECT 1, 'failing now', 'connections', 'role "app"', 10, 10, 1.0, NULL,
         'full', '10 of 10 connections in use: new sessions are refused', '{}', '{}', NULL
  UNION ALL
  SELECT 2, 'date', 'sequence', 'public.s', 90, 100, 0.9, now() + interval '3 days',
         'date', 'not a connection finding', '{}', '{}', NULL
$$;
REVOKE EXECUTE ON FUNCTION @extschema@.limit_runway_findings(numeric, interval) FROM PUBLIC;
