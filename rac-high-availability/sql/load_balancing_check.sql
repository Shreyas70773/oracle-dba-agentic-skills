-- TIER: T1 | OBSERVE | read-only connection/runtime load-balancing posture check
-- Run via SQLcl MCP run-sql on dba_ai_conn:
--   connect_db rac clb-check "@sql/load_balancing_check.sql"
--
-- Purpose: confirm the DATABASE-side prerequisites for connection load balancing
-- (CLB) and runtime load balancing (RLB / FAN) are in place:
--   * remote_listener points at the SCAN (server-side LB requires PMON registers
--     with the SCAN listeners).
--   * each service's CLB_GOAL and GOAL are set as intended.
--   * AQ_HA_NOTIFICATIONS (FAN) enabled where RLB / fast connection failover is wanted.
-- Pure SELECTs - changes NOTHING. The actual CLB_GOAL/GOAL CHANGES are applied by
-- the host script lb_config.sh/.ps1 via DBMS_SERVICE / srvctl (T2, gated).
--
-- Stable across 19c and 23ai. dba_ai_conn needs SELECT on the referenced views. No SYSDBA.

SET FEEDBACK OFF
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR CONTINUE

PROMPT ============================================================
PROMPT  CONNECTION / RUNTIME LOAD-BALANCING POSTURE (read-only)
PROMPT ============================================================

PROMPT
PROMPT -- remote_listener should resolve to the SCAN (host:port or EZConnect/TNS alias) --
PROMPT -- Empty remote_listener on RAC => instances do NOT register with SCAN => no server-side CLB.
COLUMN name  FORMAT A18
COLUMN value FORMAT A80
SELECT name, value
FROM   v$parameter
WHERE  name IN ('remote_listener','local_listener','listener_networks')
ORDER  BY name;

PROMPT
PROMPT -- Per-service load-balancing attributes --
PROMPT -- CLB_GOAL: LONG  = long-lived connections (most apps, connection pools) -> balance by SESSION COUNT
PROMPT --           SHORT = short-lived connections                            -> use RLB advisory (GOAL)
PROMPT -- GOAL (RLB): SERVICE_TIME | THROUGHPUT | NONE  (requires FAN / AQ_HA_NOTIFICATIONS=TRUE)
COLUMN name      FORMAT A30 HEADING 'SERVICE'
COLUMN goal      FORMAT A14 HEADING 'GOAL(RLB)'
COLUMN clb_goal  FORMAT A10 HEADING 'CLB_GOAL'
COLUMN aq_ha_notifications FORMAT A6 HEADING 'FAN?'
SELECT name, goal, clb_goal, aq_ha_notifications
FROM   dba_services
WHERE  name NOT IN ('SYS$BACKGROUND','SYS$USERS')
ORDER  BY name;

PROMPT
PROMPT -- Is this database actually clustered? (CLB is only meaningful across >1 instance) --
SELECT (SELECT value FROM v$parameter WHERE name='cluster_database') AS cluster_database,
       (SELECT COUNT(*) FROM gv$instance) AS open_instances
FROM   dual;

PROMPT
PROMPT -- Current session distribution across instances per service (is balancing working?) --
COLUMN service_name FORMAT A30 HEADING 'SERVICE'
COLUMN inst_id      FORMAT 999 HEADING 'INST'
COLUMN sessions     FORMAT 99999 HEADING 'SESSIONS'
SELECT service_name, inst_id, COUNT(*) AS sessions
FROM   gv$session
WHERE  type = 'USER'
  AND  service_name NOT IN ('SYS$BACKGROUND','SYS$USERS')
GROUP  BY service_name, inst_id
ORDER  BY service_name, inst_id;

PROMPT
PROMPT ============================================================
PROMPT  Interpretation hints:
PROMPT   * remote_listener empty on RAC -> set it to the SCAN (see lb_config script / runbook).
PROMPT   * Connection-pool / app-server apps: CLB_GOAL=LONG.
PROMPT   * Very short connections or RLB desired: CLB_GOAL=SHORT + GOAL=SERVICE_TIME + FAN=TRUE.
PROMPT   * Lopsided sessions across instances with LONG goal can be normal short-term; check trend.
PROMPT ============================================================
