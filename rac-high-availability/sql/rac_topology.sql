-- TIER: T1 | OBSERVE | read-only RAC cluster + instance topology report
-- Run via SQLcl MCP run-sql on the saved named connection dba_ai_conn:
--   connect_db rac rac-topology "@sql/rac_topology.sql"
--
-- Purpose: snapshot of the RAC cluster as the database sees it - instances,
-- their status, the clusterware/cluster name, and per-instance redo threads.
-- Pure SELECTs against GV$/V$ dictionary views; changes NOTHING. Safe to run any
-- time, on a single_instance (it just shows one instance) or a RAC database.
--
-- Stable across Oracle 19c and 23ai, Enterprise Edition. No SYSDBA required;
-- dba_ai_conn (least-privilege) needs SELECT on the GV$ views (granted out of band).

SET FEEDBACK OFF
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR CONTINUE

PROMPT ============================================================
PROMPT  RAC TOPOLOGY REPORT (read-only)
PROMPT ============================================================

COLUMN inst_id        FORMAT 999          HEADING 'INST'
COLUMN instance_name  FORMAT A16          HEADING 'INSTANCE'
COLUMN host_name      FORMAT A28          HEADING 'HOST'
COLUMN status         FORMAT A12          HEADING 'STATUS'
COLUMN database_status FORMAT A14         HEADING 'DB_STATUS'
COLUMN parallel       FORMAT A4           HEADING 'RAC?'

PROMPT
PROMPT -- Instances currently visible cluster-wide (GV$INSTANCE) --
SELECT inst_id, instance_name, host_name, status, database_status, parallel
FROM   gv$instance
ORDER  BY inst_id;

PROMPT
PROMPT -- Database identity & role --
COLUMN name        FORMAT A12
COLUMN db_unique_name FORMAT A16
COLUMN database_role FORMAT A18
COLUMN open_mode   FORMAT A12
SELECT name, db_unique_name, database_role, open_mode, log_mode, protection_mode
FROM   v$database;

PROMPT
PROMPT -- Cluster flag (TRUE => this is a clustered/RAC database) --
SELECT value AS cluster_database FROM v$parameter WHERE name = 'cluster_database';

PROMPT
PROMPT -- Redo threads (one enabled thread per active RAC instance) --
COLUMN thread#  FORMAT 999  HEADING 'THREAD'
COLUMN instance FORMAT A16
COLUMN status   FORMAT A8
COLUMN enabled  FORMAT A10
SELECT thread#, instance, status, enabled
FROM   v$thread
ORDER  BY thread#;

PROMPT
PROMPT -- Active services seen per instance (GV$ACTIVE_SERVICES) --
COLUMN service_name FORMAT A30
COLUMN inst         FORMAT 999
SELECT inst_id AS inst, name AS service_name
FROM   gv$active_services
WHERE  name NOT LIKE 'SYS%'
ORDER  BY name, inst_id;

PROMPT
PROMPT ============================================================
PROMPT  END RAC TOPOLOGY REPORT
PROMPT ============================================================
