-- rac_instance_status.sql
-- TIER: T1 | OBSERVE | read-only RAC instance / interconnect monitor (in-DB view)
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @rac_instance_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition. RAC (and harmless on single_instance).
-- No DML/DDL. Complements the host-level srvctl/crsctl check (rac_monitor.sh/.ps1) which
-- sees the clusterware / node layer that SQL cannot reach.
--
-- Expected instance count is wrapper-supplied via &&EXPECTED_INSTANCES (default 0 = auto:
-- compare active instances vs the count known to the DB).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 120
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE EXPECTED_INSTANCES = 0

PROMPT === Active instances — GV$INSTANCE ===
COLUMN instance_name FORMAT A18
COLUMN host_name     FORMAT A28
COLUMN status        FORMAT A12
COLUMN db_status     FORMAT A14
COLUMN startup_time  FORMAT A18
SELECT inst_id,
       instance_name,
       host_name,
       status,
       database_status AS db_status,
       TO_CHAR(startup_time, 'YYYY-MM-DD HH24:MI') AS startup_time
FROM   gv$instance
ORDER  BY inst_id;

PROMPT
PROMPT === Cluster interconnect — GV$CLUSTER_INTERCONNECTS ===
COLUMN name      FORMAT A14
COLUMN ip_address FORMAT A22
COLUMN source    FORMAT A40
SELECT inst_id, name, ip_address, is_public, source
FROM   gv$cluster_interconnects
ORDER  BY inst_id, name;

PROMPT
PROMPT === Global cache / block transfer health (top waits) — GV$SYSTEM_EVENT ===
COLUMN event       FORMAT A36
COLUMN total_waits FORMAT 999999999990
COLUMN avg_ms      FORMAT 999990.99
SELECT inst_id,
       event,
       total_waits,
       ROUND(time_waited_micro / DECODE(total_waits, 0, 1, total_waits) / 1000, 2) AS avg_ms
FROM   gv$system_event
WHERE  event IN ('gc cr block busy', 'gc current block busy',
                 'gc cr block lost', 'gc current block lost',
                 'gc buffer busy acquire', 'gc buffer busy release')
ORDER  BY inst_id, total_waits DESC;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL is_rac=' || (SELECT LOWER(value) FROM v$parameter WHERE name = 'cluster_database') FROM dual;
SELECT 'KEYVAL active_instances=' || TO_CHAR(COUNT(*)) FROM gv$instance WHERE status = 'OPEN';
SELECT 'KEYVAL instances_not_open=' || TO_CHAR(COUNT(*)) FROM gv$instance WHERE status <> 'OPEN';
SELECT 'KEYVAL gc_blocks_lost=' ||
       TO_CHAR(NVL(SUM(total_waits), 0))
FROM   gv$system_event
WHERE  event IN ('gc cr block lost', 'gc current block lost');
SELECT 'KEYVAL expected_instances=' || TO_CHAR(&&EXPECTED_INSTANCES) FROM dual;
SET HEADING ON

PROMPT === rac_instance_status.sql complete ===
