-- cluster_status.sql
-- TIER: T1 | OBSERVE | read-only RAC / Clusterware in-DB status report
-- Run via SQLcl saved connection dba_ai_conn:  @cluster_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (RAC + single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines are machine-parseable.
--
-- This is the IN-DB half of clusterware troubleshooting. The OS/GI half
-- (crsctl/srvctl/olsnodes/ocrcheck) lives in scripts/clusterware_diag.{sh,ps1}
-- because the GI stack is a host-level concern that cannot run through SQLcl MCP.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Cluster awareness / instance roster — GV$INSTANCE ===
COLUMN inst_id        FORMAT 9990
COLUMN instance_name  FORMAT A18
COLUMN host_name      FORMAT A30
COLUMN status         FORMAT A12
COLUMN database_status FORMAT A16
COLUMN startup_time   FORMAT A20
SELECT inst_id,
       instance_name,
       host_name,
       status,
       database_status,
       TO_CHAR(startup_time, 'YYYY-MM-DD HH24:MI') AS startup_time
FROM   gv$instance
ORDER  BY inst_id;

PROMPT
PROMPT === Is this a clustered (RAC) database? — V$PARAMETER cluster_database ===
COLUMN name  FORMAT A24
COLUMN value FORMAT A40
SELECT name, value
FROM   v$parameter
WHERE  name IN ('cluster_database','cluster_database_instances','instance_number',
                'thread','db_unique_name')
ORDER  BY name;

PROMPT
PROMPT === Active instances seen by this node — GV$ACTIVE_INSTANCES ===
COLUMN inst_number FORMAT 99990
COLUMN inst_name   FORMAT A40
SELECT inst_number, inst_name FROM gv$active_instances ORDER BY inst_number;

PROMPT
PROMPT === Per-instance redo thread state — GV$THREAD ===
COLUMN thread#  FORMAT 9990
COLUMN status   FORMAT A10
COLUMN enabled  FORMAT A10
COLUMN groups   FORMAT 9990
COLUMN instance FORMAT A18
SELECT thread#, status, enabled, groups, instance
FROM   gv$thread
ORDER  BY thread#;

PROMPT
PROMPT === Services and the instances they run on — GV$ACTIVE_SERVICES ===
COLUMN service_name FORMAT A36
COLUMN inst_id      FORMAT 9990
COLUMN network_name FORMAT A36
SELECT inst_id, name AS service_name, network_name
FROM   gv$active_services
WHERE  name NOT LIKE 'SYS$%'
ORDER  BY name, inst_id;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL cluster_database=' || NVL(value,'NULL')
FROM   v$parameter WHERE name='cluster_database';
SELECT 'KEYVAL open_instances=' || TO_CHAR(COUNT(*))
FROM   gv$instance WHERE status='OPEN';
SELECT 'KEYVAL total_instances=' || TO_CHAR(COUNT(*)) FROM gv$instance;
SELECT 'KEYVAL db_unique_name=' || NVL(value,'NULL')
FROM   v$parameter WHERE name='db_unique_name';
SET HEADING ON

PROMPT === cluster_status.sql complete ===
