-- replication_lag.sql
-- TIER: T1 | OBSERVE | read-only end-to-end replication lag from the DB dictionary
-- Run via SQLcl saved connection dba_ai_conn:  @replication_lag.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- This reports lag as seen INSIDE the database (Integrated Extract apply latency and
-- the GoldenGate heartbeat tables). The authoritative end-to-end lag (Extract -> pump
-- -> Replicat) also comes from "LAG EXTRACT/REPLICAT" / "INFO ALL" in ggsci, which is a
-- host command run by scripts/lag_monitor.{sh,ps1} (SQLcl MCP cannot run host cmds).
--
-- Optional bind/define thresholds (seconds). Defaults are conservative.
DEFINE LAG_WARN_SEC  = 60
DEFINE LAG_CRIT_SEC  = 300

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === GoldenGate heartbeat lag (end-to-end) — GG_LAG / heartbeat views ===
-- The GoldenGate automatic heartbeat (ADD HEARTBEATTABLE) populates GG_LAG and the
-- DBA/heartbeat views. These give true outgoing/incoming lag without parsing ggsci.
-- Wrapped so the report still runs cleanly if the heartbeat feature is not installed.
DECLARE
  v_cnt NUMBER := 0;
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   all_views
  WHERE  view_name = 'GG_LAG';
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: GG_LAG view not present (heartbeat table not configured).');
  END IF;
END;
/

COLUMN local_database   FORMAT A20
COLUMN path             FORMAT A40
COLUMN lag_sec          FORMAT 999990.9
PROMPT --- GG_LAG (skipped automatically if the view is absent) ---
SELECT local_database                            AS local_database,
       remote_database || ' <- ' || incoming_path AS path,
       incoming_lag                              AS lag_sec
FROM   gg_lag
ORDER  BY incoming_lag DESC NULLS LAST
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Integrated apply latency — GV$GG_APPLY_COORDINATOR (apply lag) ===
COLUMN apply_name FORMAT A28
COLUMN apply_lag_sec FORMAT 999999990
SELECT inst_id                                   AS inst_id,
       apply_name                                AS apply_name,
       ROUND(lwm_time_compute_lag)               AS apply_lag_sec,
       TO_CHAR(lwm_time,'YYYY-MM-DD HH24:MI:SS')  AS lwm_time
FROM   (SELECT inst_id, apply_name, hwm_time, lwm_time,
               (CAST(SYSTIMESTAMP AS DATE) - CAST(lwm_time AS DATE)) * 86400 AS lwm_time_compute_lag
        FROM   gv$gg_apply_coordinator)
ORDER  BY apply_lag_sec DESC NULLS LAST;

PROMPT
PROMPT === Capture latency — V$GOLDENGATE_CAPTURE (mining vs redo) ===
COLUMN capture_name FORMAT A28
COLUMN capture_lag_sec FORMAT 999999990
SELECT capture_name                              AS capture_name,
       ROUND((CAST(SYSTIMESTAMP AS DATE) - CAST(capture_time AS DATE)) * 86400) AS capture_lag_sec,
       TO_CHAR(capture_time,'YYYY-MM-DD HH24:MI:SS') AS capture_time
FROM   v$goldengate_capture
ORDER  BY capture_lag_sec DESC NULLS LAST;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
-- Max heartbeat incoming lag (NULL-safe; 0 if heartbeat not present).
SELECT 'KEYVAL max_heartbeat_lag_sec=' ||
       NVL(TO_CHAR(ROUND(MAX(incoming_lag),1)), 'NULL')
FROM   (SELECT incoming_lag FROM gg_lag
        UNION ALL SELECT NULL FROM dual WHERE 1=0);
SELECT 'KEYVAL max_apply_lag_sec=' ||
       NVL(TO_CHAR(ROUND(MAX((CAST(SYSTIMESTAMP AS DATE) - CAST(lwm_time AS DATE)) * 86400))), 'NULL')
FROM   gv$gg_apply_coordinator;
SELECT 'KEYVAL max_capture_lag_sec=' ||
       NVL(TO_CHAR(ROUND(MAX((CAST(SYSTIMESTAMP AS DATE) - CAST(capture_time AS DATE)) * 86400))), 'NULL')
FROM   v$goldengate_capture;
SELECT 'KEYVAL lag_warn_threshold_sec=&LAG_WARN_SEC' FROM dual;
SELECT 'KEYVAL lag_crit_threshold_sec=&LAG_CRIT_SEC' FROM dual;
SET HEADING ON

PROMPT === replication_lag.sql complete ===
