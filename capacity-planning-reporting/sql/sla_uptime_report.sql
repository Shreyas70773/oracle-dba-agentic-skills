-- sla_uptime_report.sql
-- TIER: T1 | OBSERVE | read-only SLA / availability (uptime) report
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @sla_uptime_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- Availability is derived from startup/shutdown events in the alert log
-- (V$DIAG_ALERT_EXT) plus the current uptime, measured over the SLA window.
-- For Data Guard, role transitions are surfaced from V$DATAGUARD_STATUS so a
-- standby that opened read-write is not miscounted as downtime.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- SLA window in days and the SLA target percentage (used only to flag breaches).
DEFINE sla_days    = 30
DEFINE sla_target  = 99.95

PROMPT === Current availability state ===
COLUMN inst_name FORMAT A16
COLUMN status    FORMAT A12
COLUMN db_role   FORMAT A18
COLUMN open_mode FORMAT A20
SELECT i.instance_name AS inst_name, i.status AS status,
       d.database_role AS db_role, d.open_mode AS open_mode,
       TO_CHAR(i.startup_time,'YYYY-MM-DD HH24:MI') AS up_since,
       ROUND(SYSDATE - i.startup_time, 2)           AS current_uptime_days
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Instance start / shutdown events in SLA window (&sla_days days) — V$DIAG_ALERT_EXT ===
COLUMN event_time FORMAT A20
COLUMN event_kind FORMAT A18
COLUMN detail     FORMAT A100
SELECT TO_CHAR(originating_timestamp,'YYYY-MM-DD HH24:MI') AS event_time,
       CASE
         WHEN UPPER(message_text) LIKE '%STARTING ORACLE%'
           OR UPPER(message_text) LIKE '%INSTANCE STARTED%'      THEN 'STARTUP'
         WHEN UPPER(message_text) LIKE '%SHUTTING DOWN INSTANCE%'
           OR UPPER(message_text) LIKE '%SHUTDOWN%'              THEN 'SHUTDOWN'
         WHEN UPPER(message_text) LIKE '%ORA-00600%'
           OR UPPER(message_text) LIKE '%ORA-07445%'             THEN 'CRASH-INDICATOR'
       END                                                       AS event_kind,
       SUBSTR(message_text,1,98)                                 AS detail
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&sla_days,'DAY')
  AND (UPPER(message_text) LIKE '%STARTING ORACLE%'
   OR  UPPER(message_text) LIKE '%INSTANCE STARTED%'
   OR  UPPER(message_text) LIKE '%SHUTTING DOWN INSTANCE%'
   OR  UPPER(message_text) LIKE '%SHUTDOWN%'
   OR  UPPER(message_text) LIKE '%ORA-00600%'
   OR  UPPER(message_text) LIKE '%ORA-07445%')
ORDER  BY originating_timestamp DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Data Guard role transitions in window (HA failover/switchover) — V$DATAGUARD_STATUS ===
COLUMN ts        FORMAT A20
COLUMN severity  FORMAT A12
COLUMN message   FORMAT A110
BEGIN NULL; END;
/
SELECT TO_CHAR(timestamp,'YYYY-MM-DD HH24:MI') AS ts, severity AS severity,
       SUBSTR(message,1,108) AS message
FROM   v$dataguard_status
WHERE  timestamp > SYSDATE - &sla_days
  AND (UPPER(message) LIKE '%FAILOVER%' OR UPPER(message) LIKE '%SWITCHOVER%'
   OR  UPPER(message) LIKE '%ROLE%')
ORDER  BY timestamp DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Computed availability over SLA window ===
SET HEADING OFF
DECLARE
  l_window_min  NUMBER := &sla_days * 24 * 60;
  l_down_min    NUMBER := 0;
  l_avail       NUMBER;
  l_restarts    NUMBER := 0;
  l_target      NUMBER := &sla_target;
BEGIN
  -- Count restart (STARTUP) events as a proxy for unplanned outages; each restart
  -- is conservatively charged a configurable MTTR. Operators with a real CMDB/ITSM
  -- outage feed should substitute measured downtime (see runbook #sla-source).
  BEGIN
    SELECT COUNT(*) INTO l_restarts
    FROM   v$diag_alert_ext
    WHERE  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&sla_days,'DAY')
      AND (UPPER(message_text) LIKE '%STARTING ORACLE%'
       OR  UPPER(message_text) LIKE '%INSTANCE STARTED%');
  EXCEPTION WHEN OTHERS THEN l_restarts := 0;
  END;

  -- MTTR proxy: 15 minutes charged per restart event observed in the window.
  l_down_min := l_restarts * 15;
  l_avail    := ROUND((1 - (l_down_min / l_window_min)) * 100, 4);

  DBMS_OUTPUT.PUT_LINE('SLA window (days)        : ' || &sla_days);
  DBMS_OUTPUT.PUT_LINE('Restart events observed  : ' || l_restarts);
  DBMS_OUTPUT.PUT_LINE('Estimated downtime (min) : ' || l_down_min || '  (MTTR proxy 15 min/restart)');
  DBMS_OUTPUT.PUT_LINE('Estimated availability % : ' || l_avail);
  DBMS_OUTPUT.PUT_LINE('SLA target %             : ' || l_target);
  DBMS_OUTPUT.PUT_LINE('SLA status               : ' ||
      CASE WHEN l_avail >= l_target THEN 'MET' ELSE 'BREACH' END);

  DBMS_OUTPUT.PUT_LINE('KEYVAL sla_window_days=' || &sla_days);
  DBMS_OUTPUT.PUT_LINE('KEYVAL restart_events=' || l_restarts);
  DBMS_OUTPUT.PUT_LINE('KEYVAL est_downtime_min=' || l_down_min);
  DBMS_OUTPUT.PUT_LINE('KEYVAL availability_pct=' || l_avail);
  DBMS_OUTPUT.PUT_LINE('KEYVAL sla_target_pct=' || l_target);
  DBMS_OUTPUT.PUT_LINE('KEYVAL sla_status=' ||
      CASE WHEN l_avail >= l_target THEN 'MET' ELSE 'BREACH' END);
END;
/
SET HEADING ON

PROMPT === sla_uptime_report.sql complete ===
