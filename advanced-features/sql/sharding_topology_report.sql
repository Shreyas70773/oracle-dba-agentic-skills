-- sharding_topology_report.sql
-- TIER: T1 | OBSERVE | read-only Oracle Sharding topology / chunk distribution report
-- Run via SQLcl saved connection dba_ai_conn (on the SHARD CATALOG database):
--   @sharding_topology_report.sql
-- No DML/DDL. Sharding SETUP/management (GDSCTL, shard directors, srvctl, chunk moves)
-- is host-level and TIER 3 -- see references/runbooks.md#sharding. This file only INSPECTS.
-- Gracefully degrades if sharding views are absent (non-sharded DB) -> prints a KEYVAL note.
-- Runs on Oracle 19c and 23ai, EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE          -- non-sharded DBs lack these views; do not hard-fail

PROMPT === Sharding presence probe ===
-- Detect a shard CATALOG by the presence of the GSMADMIN_INTERNAL metadata objects.
-- NOTE: DBA_VIEWS.VIEW_NAME is the bare object name (never OWNER.OBJECT), and
-- GSMADMIN_INTERNAL.DATABASE/CHUNKS are TABLES (not views), so the old DBA_VIEWS
-- probe never matched and reported 0 even on a real catalog. Probe DBA_OBJECTS for
-- the GSMADMIN_INTERNAL schema objects this report actually reads. A value of 0
-- means "not a shard catalog" -> the wrapper logs finding=not_a_shard_catalog.
SET HEADING OFF
SELECT 'KEYVAL gsmcatalog_views=' || TO_CHAR(COUNT(*))
FROM   dba_objects
WHERE  owner = 'GSMADMIN_INTERNAL'
  AND  object_name IN ('DATABASE','CHUNKS','SHARDED_TABLES')
  AND  object_type IN ('TABLE','VIEW');
SET HEADING ON

PROMPT
PROMPT === Shard databases (GSMADMIN_INTERNAL.DATABASE on the catalog) ===
COLUMN name        FORMAT A24
COLUMN status      FORMAT A12
COLUMN region      FORMAT A16
COLUMN shard_group FORMAT A18
BEGIN
  NULL;  -- guard block; the SELECTs below CONTINUE on ORA-00942 if not a shard catalog.
END;
/
SELECT name, status, region, shard_group
FROM   gsmadmin_internal.database
ORDER  BY shard_group, name;

PROMPT
PROMPT === Chunk distribution (GSMADMIN_INTERNAL.CHUNKS) ===
COLUMN shard_name FORMAT A28
SELECT a.name AS shard_name, COUNT(*) AS chunk_count
FROM   gsmadmin_internal.chunks c
JOIN   gsmadmin_internal.database a ON a.database_num = c.target_database_num
GROUP  BY a.name
ORDER  BY chunk_count DESC;

PROMPT
PROMPT === Sharded tables & table families (catalog) ===
SELECT owner, table_name
FROM   dba_tables
WHERE  table_name IN (SELECT table_name FROM gsmadmin_internal.sharded_tables)
ORDER  BY owner, table_name;

PROMPT === sharding_topology_report.sql complete ===
PROMPT === (If the SELECTs above returned ORA-00942, this DB is not a shard catalog;)
PROMPT === (manage sharding only via references/runbooks.md#sharding -- TIER 3.)
