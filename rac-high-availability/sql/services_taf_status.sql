-- services_taf_status.sql
-- TIER: T1 | OBSERVE | read-only Application Continuity / TAF / service attribute report
-- Run via SQLcl saved connection dba_ai_conn:  @services_taf_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (RAC + single_instance + Data Guard).
-- No DML/DDL. No secrets.
--
-- This shows the IN-DB view of services and their HA attributes. The AUTHORITATIVE
-- service definition (FAILOVER_TYPE, COMMIT_OUTCOME, REPLAY_INITIATION_TIMEOUT,
-- DRAIN_TIMEOUT, etc.) is set with srvctl at the GI level — see
-- scripts/configure_service_ac.{sh,ps1} and the runbook. DBA_SERVICES reflects
-- whatever srvctl/DBMS_SERVICE last applied.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Defined services + HA / TAF / Application Continuity attributes — DBA_SERVICES ===
COLUMN name                  FORMAT A30
COLUMN failover_type         FORMAT A14
COLUMN failover_method       FORMAT A12
COLUMN failover_retries      FORMAT 99990
COLUMN failover_delay        FORMAT 99990
COLUMN commit_outcome        FORMAT A14
COLUMN aq_ha_notifications    FORMAT A8
SELECT name,
       failover_type,
       failover_method,
       failover_retries,
       failover_delay,
       commit_outcome,
       aq_ha_notifications
FROM   dba_services
WHERE  name NOT LIKE 'SYS$%'
ORDER  BY name;

PROMPT
PROMPT === Application Continuity replay attributes — DBA_SERVICES (replay columns) ===
PROMPT (FAILOVER_TYPE: NONE | SESSION (TAF select/none) | TRANSACTION (Application Continuity).
PROMPT  AC requires FAILOVER_TYPE=TRANSACTION + a FAN-aware client + COMMIT_OUTCOME=TRUE.)
COLUMN name                       FORMAT A30
COLUMN failover_type              FORMAT A14
COLUMN replay_initiation_timeout  FORMAT 999990
COLUMN failover_restore           FORMAT A14
COLUMN drain_timeout              FORMAT 999990
COLUMN session_state_consistency  FORMAT A18
SELECT name,
       failover_type,
       replay_initiation_timeout,
       failover_restore,
       drain_timeout,
       session_state_consistency
FROM   dba_services
WHERE  name NOT LIKE 'SYS$%'
ORDER  BY name;

PROMPT
PROMPT === Where each service is currently running — GV$ACTIVE_SERVICES ===
COLUMN inst_id      FORMAT 9990
COLUMN service_name FORMAT A36
COLUMN network_name FORMAT A36
SELECT inst_id, name AS service_name, network_name
FROM   gv$active_services
WHERE  name NOT LIKE 'SYS$%'
ORDER  BY name, inst_id;

PROMPT
PROMPT === Sessions currently protected by TAF / failover — GV$SESSION (failover columns) ===
COLUMN inst_id        FORMAT 9990
COLUMN failover_type  FORMAT A14
COLUMN failover_method FORMAT A14
COLUMN failed_over    FORMAT A12
COLUMN sessions       FORMAT 999990
SELECT inst_id, failover_type, failover_method, failed_over, COUNT(*) AS sessions
FROM   gv$session
WHERE  type='USER'
GROUP  BY inst_id, failover_type, failover_method, failed_over
ORDER  BY inst_id, failover_type;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL services_total=' || TO_CHAR(COUNT(*))
FROM   dba_services WHERE name NOT LIKE 'SYS$%';
SELECT 'KEYVAL services_ac_transaction=' || TO_CHAR(COUNT(*))
FROM   dba_services WHERE name NOT LIKE 'SYS$%' AND failover_type='TRANSACTION';
SELECT 'KEYVAL services_taf_session=' || TO_CHAR(COUNT(*))
FROM   dba_services WHERE name NOT LIKE 'SYS$%' AND failover_type='SESSION';
SELECT 'KEYVAL services_no_failover=' || TO_CHAR(COUNT(*))
FROM   dba_services WHERE name NOT LIKE 'SYS$%'
  AND (failover_type IS NULL OR failover_type='NONE');
SET HEADING ON

PROMPT === services_taf_status.sql complete ===
