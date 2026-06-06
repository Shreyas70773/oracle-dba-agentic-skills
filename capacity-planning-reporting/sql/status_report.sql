-- status_report.sql
-- TIER: T1 | OBSERVE | read-only daily / weekly DB status + capacity snapshot
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @status_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- Optional bind: set DEFINE window_days to widen the lookback (default 7).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE window_days = 7

PROMPT === Instance / database identity & role (single_instance + Data Guard aware) ===
COLUMN inst_name   FORMAT A16
COLUMN host_name   FORMAT A28
COLUMN db_name     FORMAT A14
COLUMN db_role     FORMAT A18
COLUMN open_mode   FORMAT A20
COLUMN status      FORMAT A12
SELECT i.instance_name                                   AS inst_name,
       i.host_name                                       AS host_name,
       d.name                                            AS db_name,
       d.database_role                                   AS db_role,
       d.open_mode                                       AS open_mode,
       i.status                                          AS status,
       TO_CHAR(i.startup_time, 'YYYY-MM-DD HH24:MI')     AS startup_time
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Uptime since last instance start ===
COLUMN uptime_days FORMAT 99990.9
SELECT ROUND(SYSDATE - startup_time, 1)                  AS uptime_days,
       TO_CHAR(startup_time, 'YYYY-MM-DD HH24:MI')       AS startup_time
FROM   v$instance;

PROMPT
PROMPT === Tablespace fullness (top 15 by pct used) — DBA_TABLESPACE_USAGE_METRICS ===
COLUMN tablespace_name FORMAT A30
COLUMN used_pct        FORMAT 9990.99
COLUMN used_gb         FORMAT 999990.99
SELECT m.tablespace_name                                              AS tablespace_name,
       ROUND(m.used_percent, 2)                                       AS used_pct,
       ROUND(m.used_space  * (SELECT block_size FROM dba_tablespaces t
                              WHERE t.tablespace_name = m.tablespace_name)
             / 1073741824, 2)                                         AS used_gb
FROM   dba_tablespace_usage_metrics m
ORDER  BY m.used_percent DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Alert-log severity-1 errors (last &window_days days) — V$DIAG_ALERT_EXT ===
COLUMN originating_timestamp FORMAT A22
COLUMN message_text          FORMAT A120
SELECT TO_CHAR(originating_timestamp, 'YYYY-MM-DD HH24:MI')           AS originating_timestamp,
       SUBSTR(message_text, 1, 118)                                   AS message_text
FROM   v$diag_alert_ext
WHERE  message_level <= 1
  AND  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&window_days, 'DAY')
ORDER  BY originating_timestamp DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === FRA usage (recovery area pressure) — V$RECOVERY_AREA_USAGE ===
COLUMN file_type            FORMAT A24
COLUMN pct_used             FORMAT 9990.99
COLUMN pct_reclaimable      FORMAT 9990.99
SELECT file_type                                         AS file_type,
       percent_space_used                                AS pct_used,
       percent_space_reclaimable                         AS pct_reclaimable,
       number_of_files                                   AS number_of_files
FROM   v$recovery_area_usage
ORDER  BY percent_space_used DESC;

PROMPT
PROMPT === Blocked / problem sessions snapshot — V$SESSION ===
COLUMN blocked   FORMAT 999990
COLUMN active    FORMAT 999990
SELECT SUM(CASE WHEN blocking_session IS NOT NULL THEN 1 ELSE 0 END)  AS blocked,
       SUM(CASE WHEN status = 'ACTIVE' THEN 1 ELSE 0 END)             AS active,
       COUNT(*)                                                       AS total_sessions
FROM   v$session
WHERE  type = 'USER';

PROMPT
PROMPT === KEYVAL summary (machine-parseable; drives alerting thresholds) ===
SET HEADING OFF
SELECT 'KEYVAL uptime_days=' || TO_CHAR(ROUND(SYSDATE - startup_time, 1)) FROM v$instance;
SELECT 'KEYVAL db_role=' || REPLACE(database_role, ' ', '_') FROM v$database;
SELECT 'KEYVAL open_mode=' || REPLACE(open_mode, ' ', '_') FROM v$database;
SELECT 'KEYVAL max_ts_used_pct=' ||
       NVL(TO_CHAR(ROUND(MAX(used_percent), 2)), '0')
FROM   dba_tablespace_usage_metrics;
SELECT 'KEYVAL fra_pct_used=' ||
       NVL(TO_CHAR(ROUND(SUM(percent_space_used), 2)), '0')
FROM   v$recovery_area_usage;
SELECT 'KEYVAL sev1_errors_window=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  message_level <= 1
  AND  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&window_days, 'DAY');
SELECT 'KEYVAL blocked_sessions=' ||
       TO_CHAR(SUM(CASE WHEN blocking_session IS NOT NULL THEN 1 ELSE 0 END))
FROM   v$session WHERE type = 'USER';
SET HEADING ON

PROMPT === status_report.sql complete ===
