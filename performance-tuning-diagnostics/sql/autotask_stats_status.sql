-- autotask_stats_status.sql
-- TIER: T1 | OBSERVE | read-only status of the automatic optimizer stats autotask
-- Run via SQLcl saved connection dba_ai_conn:  @autotask_stats_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Reports whether the "auto optimizer stats collection" autotask is
-- ENABLED, its maintenance windows, and recent client history. Emits KEYVAL.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Autotask client status — DBA_AUTOTASK_CLIENT ===
COLUMN client_name FORMAT A40
COLUMN status      FORMAT A10
COLUMN attributes  FORMAT A30 TRUNC
SELECT client_name, status, attributes
FROM   dba_autotask_client
ORDER  BY client_name;

PROMPT
PROMPT === Maintenance windows attached to the task — DBA_AUTOTASK_WINDOW_CLIENTS ===
COLUMN window_name FORMAT A24
COLUMN window_next_time FORMAT A28
COLUMN optimizer_stats FORMAT A16
SELECT window_name,
       TO_CHAR(window_next_time,'YYYY-MM-DD HH24:MI:SS') AS window_next_time,
       optimizer_stats
FROM   dba_autotask_window_clients
ORDER  BY window_next_time;

PROMPT
PROMPT === Recent auto-stats task runs — DBA_AUTOTASK_CLIENT_HISTORY (last 14d) ===
COLUMN client_name FORMAT A40
COLUMN window_start FORMAT A20
COLUMN jobs_created FORMAT 99990 HEADING 'JOBS'
COLUMN jobs_completed FORMAT 99990 HEADING 'DONE'
SELECT client_name,
       TO_CHAR(window_start_time,'YYYY-MM-DD HH24:MI:SS') AS window_start,
       jobs_created,
       jobs_completed
FROM   dba_autotask_client_history
WHERE  client_name = 'auto optimizer stats collection'
  AND  window_start_time > SYSTIMESTAMP - INTERVAL '14' DAY
ORDER  BY window_start_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL autostats_status=' ||
       NVL((SELECT status FROM dba_autotask_client
             WHERE client_name = 'auto optimizer stats collection'),'UNKNOWN')
FROM dual;
SET HEADING ON

PROMPT === autotask_stats_status.sql complete ===
