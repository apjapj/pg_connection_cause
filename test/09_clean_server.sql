-- 09_clean_server.sql: a clean server has no ranked holder group.
--
-- This must run in its own file and transaction. The reader's first call in a transaction fixes the
-- activity snapshot for that transaction, so asserting it before another file's fixtures made the
-- dblink sessions those fixtures create invisible to pg_stat_activity and to the reader. The
-- template adoption moved this assertion into 01_connection_cause.sql and reproduced exactly that.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(1);

SELECT is((SELECT count(*) FROM public.connection_cause() WHERE rank IS NOT NULL), 0::bigint,
          'a clean server has no ranked holder group');

SELECT * FROM finish();
ROLLBACK;
