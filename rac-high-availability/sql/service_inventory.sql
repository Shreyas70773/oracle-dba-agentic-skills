-- TIER: T1 | OBSERVE | read-only database-service inventory + workload-management attributes
-- Run via SQLcl MCP run-sql on dba_ai_conn:
--   connect_db rac svc-inventory "@sql/service_inventory.sql"
--
-- Purpose: show the services DEFINED in the database data dictionary
-- (DBA_SERVICES) and the services CURRENTLY RUNNING per instance
-- (GV$ACTIVE_SERVICES), plus their connection-load-balancing-relevant
-- attributes (goal, clb_goal, failover settings). This is the in-DB companion
-- to the host-level `srvctl config service` view; together they confirm the
-- cluster (srvctl/OCR) and the database agree on service definitions.
--
-- Read-only. Stable across 19c and 23ai. dba_ai_conn needs SELECT on DBA_SERVICES
-- and the GV$ views (granted out of band). No SYSDBA.

SET FEEDBACK OFF
SET LINESIZE 220
SET PAGESIZE 200
WHENEVER SQLERROR CONTINUE

PROMPT ============================================================
PROMPT  DATABASE SERVICE INVENTORY (read-only)
PROMPT ============================================================

PROMPT
PROMPT -- Services defined in the data dictionary (DBA_SERVICES) --
PROMPT -- GOAL: runtime load-balancing goal fed to FAN/RLB (NONE|SERVICE_TIME|THROUGHPUT)
PROMPT -- CLB_GOAL: connection load-balancing goal used by the listener (LONG|SHORT)
COLUMN name          FORMAT A30  HEADING 'SERVICE'
COLUMN network_name  FORMAT A30  HEADING 'NETWORK_NAME'
COLUMN goal          FORMAT A14  HEADING 'GOAL(RLB)'
COLUMN clb_goal      FORMAT A10  HEADING 'CLB_GOAL'
COLUMN aq_ha_notifications FORMAT A6 HEADING 'FAN?'
COLUMN failover_method FORMAT A10 HEADING 'FO_METHOD'
COLUMN failover_type   FORMAT A10 HEADING 'FO_TYPE'
SELECT name, network_name, goal, clb_goal, aq_ha_notifications,
       failover_method, failover_type
FROM   dba_services
WHERE  name NOT IN ('SYS$BACKGROUND','SYS$USERS')
ORDER  BY name;

PROMPT
PROMPT -- Services CURRENTLY RUNNING, by instance (GV$ACTIVE_SERVICES) --
COLUMN inst_id      FORMAT 999  HEADING 'INST'
COLUMN service_name FORMAT A30  HEADING 'SERVICE'
COLUMN network_name FORMAT A30  HEADING 'NETWORK_NAME'
SELECT inst_id, name AS service_name, network_name
FROM   gv$active_services
WHERE  name NOT LIKE 'SYS$%'
ORDER  BY name, inst_id;

PROMPT
PROMPT -- Sessions per service per instance (rough current workload spread) --
COLUMN service_name FORMAT A30 HEADING 'SERVICE'
COLUMN inst_id      FORMAT 999 HEADING 'INST'
COLUMN sessions     FORMAT 9999 HEADING 'SESSIONS'
SELECT service_name, inst_id, COUNT(*) AS sessions
FROM   gv$session
WHERE  service_name NOT IN ('SYS$BACKGROUND','SYS$USERS')
GROUP  BY service_name, inst_id
ORDER  BY service_name, inst_id;

PROMPT
PROMPT ============================================================
PROMPT  END SERVICE INVENTORY
PROMPT ============================================================
