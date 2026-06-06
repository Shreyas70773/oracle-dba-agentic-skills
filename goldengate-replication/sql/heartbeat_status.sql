-- heartbeat_status.sql
-- TIER: T1 | OBSERVE | read-only GoldenGate heartbeat table health + freshness
-- Run via SQLcl saved connection dba_ai_conn:  @heartbeat_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- The GoldenGate automatic heartbeat (ADD HEARTBEATTABLE) maintains:
--   GGS_HEARTBEAT / GGS_HEARTBEAT_HISTORY (data) and the GG_HEARTBEAT / GG_LAG /
--   GG_HEARTBEAT_HISTORY views. This report checks the heartbeat is INSTALLED,
--   the seed row is being UPDATED on schedule (freshness), and surfaces the
--   per-path outgoing/incoming/total lag the heartbeat measures.
--
-- Optional define: staleness threshold in seconds for the freshness check.
DEFINE HB_STALE_SEC = 120

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Is the GoldenGate heartbeat installed in this DB? ===
DECLARE
  v_views NUMBER;
  v_seed  NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_views FROM all_views WHERE view_name IN ('GG_HEARTBEAT','GG_LAG');
  IF v_views = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL heartbeat_installed=0');
    DBMS_OUTPUT.PUT_LINE('NOTE: GoldenGate heartbeat views absent. Configure with:');
    DBMS_OUTPUT.PUT_LINE('      GGSCI> ADD HEARTBEATTABLE   (see runbooks.md#gg-install).');
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL heartbeat_installed=1');
  END IF;
END;
/

PROMPT
PROMPT === Heartbeat freshness — newest seed update per local DB (GG_HEARTBEAT) ===
-- If the seed row stops updating, the local heartbeat scheduler/Extract has stalled
-- even if no lag is reported. Age in seconds is the early-warning signal.
COLUMN local_database FORMAT A22
COLUMN heartbeat_age_sec FORMAT 999999990
SELECT local_database                                AS local_database,
       ROUND((CAST(SYSTIMESTAMP AS DATE) - CAST(MAX(heartbeat_timestamp) AS DATE)) * 86400) AS heartbeat_age_sec,
       TO_CHAR(MAX(heartbeat_timestamp),'YYYY-MM-DD HH24:MI:SS') AS last_beat
FROM   gg_heartbeat
GROUP  BY local_database
ORDER  BY heartbeat_age_sec DESC NULLS LAST;

PROMPT
PROMPT === Per-path lag the heartbeat measures (outgoing / incoming / total) — GG_LAG ===
COLUMN path           FORMAT A46
COLUMN outgoing_sec   FORMAT 999990.9
COLUMN incoming_sec   FORMAT 999990.9
SELECT local_database || ' <- ' || remote_database  AS path,
       outgoing_lag                                  AS outgoing_sec,
       incoming_lag                                  AS incoming_sec
FROM   gg_lag
ORDER  BY incoming_lag DESC NULLS LAST
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL stale_threshold_sec=&HB_STALE_SEC' FROM dual;
-- Oldest (worst) heartbeat freshness across all local DBs.
SELECT 'KEYVAL max_heartbeat_age_sec=' ||
       NVL(TO_CHAR(ROUND(MAX((CAST(SYSTIMESTAMP AS DATE) - CAST(heartbeat_timestamp AS DATE)) * 86400))), 'NULL')
FROM   gg_heartbeat;
-- Count of paths whose incoming lag exceeds the stale threshold (proxy for "behind").
SELECT 'KEYVAL paths_over_threshold=' ||
       TO_CHAR(COUNT(*))
FROM   gg_lag
WHERE  incoming_lag > &HB_STALE_SEC;
SET HEADING ON

PROMPT === heartbeat_status.sql complete ===
