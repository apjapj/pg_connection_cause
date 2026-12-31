-- Run in each fresh database before CREATE EXTENSION pg_connection_cause: the suite's session
-- fixtures use dblink.
CREATE EXTENSION IF NOT EXISTS dblink;
