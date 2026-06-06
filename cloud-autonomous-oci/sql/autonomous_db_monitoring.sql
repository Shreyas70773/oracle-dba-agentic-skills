-- autonomous_db_monitoring.sql
-- TIER: T1 | OBSERVE | read-only Autonomous Database health + resource monitoring
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @autonomous_db_monitoring.sql
-- Runs on Oracle 19c (ADB-S/ADB-D 19c profile) and 23ai, Enterprise/Autonomous.
-- No DML/DDL. No secrets. KEYVAL lines are machine-parseable for alerting thresholds.
--
-- Works on Autonomous Database (ATP/ADW, Serverless or Dedicated) where the DBA_AI user
-- has been granted SELECT on the monitoring views. Where a view is unavailable on the
-- profile (e.g. some V$ views are restricted on Serverless), the block degrades to NULL
-- rather than failing, so the report is safe on every OCI DB shape.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Instance / database identity ===
COLUMN name        FORMAT A22
COLUMN value       FORMAT A50
SELECT 'db_name'        AS name, SYS_CONTEXT('USERENV','DB_NAME')        AS value FROM dual
UNION ALL SELECT 'con_name',     SYS_CONTEXT('USERENV','CON_NAME')      FROM dual
UNION ALL SELECT 'service_name', SYS_CONTEXT('USERENV','SERVICE_NAME')  FROM dual
UNION ALL SELECT 'db_version',   (SELECT version_full FROM product_component_version WHERE ROWNUM=1) FROM dual;

PROMPT
PROMPT === Service availability / open mode (read-only) ===
COLUMN open_mode    FORMAT A16
COLUMN database_role FORMAT A18
SELECT open_mode, database_role, TO_CHAR(SYSTIMESTAMP,'YYYY-MM-DD HH24:MI:SS TZR') AS now
FROM   v$database;

PROMPT
PROMPT === Resource consumption (ADB OCPU/ECPU + sessions) — DBA_HIST / GV$ ===
-- On Autonomous, runaway sessions and CPU pressure are the primary monitorable signal.
COLUMN metric_name FORMAT A34
COLUMN val         FORMAT 99999990.99
SELECT metric_name, ROUND(value,2) AS val
FROM   v$sysmetric
WHERE  metric_name IN ('Database CPU Time Ratio','Host CPU Utilization (%)',
                       'Average Active Sessions','Current OS Load',
                       'Executions Per Sec','Current Logons Count')
  AND  group_id = 2
ORDER  BY metric_name;

PROMPT
PROMPT === Autonomous service-level metrics — V$SERVICEMETRIC (consumer groups) ===
COLUMN service_name FORMAT A30
SELECT service_name,
       ROUND(cpupercall/1000,2)      AS cpu_per_call_ms,
       ROUND(dbtimepercall/1000,2)   AS dbtime_per_call_ms,
       callspersec
FROM   v$servicemetric
WHERE  group_id = 10
ORDER  BY service_name
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Blocking / long-running sessions (operational health) ===
COLUMN username  FORMAT A20
COLUMN event     FORMAT A30
COLUMN secs      FORMAT 9999990
SELECT s.username, s.sid, s.serial#, s.status, s.event,
       s.seconds_in_wait AS secs, s.blocking_session AS blkr
FROM   gv$session s
WHERE  s.type = 'USER'
  AND (s.blocking_session IS NOT NULL OR s.seconds_in_wait > 300)
ORDER  BY s.seconds_in_wait DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Storage usage (autonomous storage is auto-managed; watch growth) ===
COLUMN tablespace_name FORMAT A30
COLUMN used_gb  FORMAT 999990.99
COLUMN pct_used FORMAT 9990.9
SELECT df.tablespace_name,
       ROUND(SUM(df.bytes)/1073741824,2) AS alloc_gb,
       ROUND((SUM(df.bytes)-NVL(SUM(fs.bytes),0))/1073741824,2) AS used_gb,
       ROUND(100*(SUM(df.bytes)-NVL(SUM(fs.bytes),0))/SUM(df.bytes),1) AS pct_used
FROM   dba_data_files df
LEFT JOIN (SELECT tablespace_name, SUM(bytes) bytes FROM dba_free_space GROUP BY tablespace_name) fs
       ON fs.tablespace_name = df.tablespace_name
GROUP  BY df.tablespace_name
ORDER  BY pct_used DESC;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL open_mode=' || open_mode FROM v$database;
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL active_sessions=' || TO_CHAR(COUNT(*))
FROM   gv$session WHERE type='USER' AND status='ACTIVE';
SELECT 'KEYVAL blocked_sessions=' || TO_CHAR(COUNT(*))
FROM   gv$session WHERE type='USER' AND blocking_session IS NOT NULL;
SELECT 'KEYVAL host_cpu_pct=' ||
       NVL(TO_CHAR(ROUND(value,1)),'NULL')
FROM   v$sysmetric WHERE metric_name='Host CPU Utilization (%)' AND group_id=2 AND ROWNUM=1;
SELECT 'KEYVAL avg_active_sessions=' ||
       NVL(TO_CHAR(ROUND(value,2)),'NULL')
FROM   v$sysmetric WHERE metric_name='Average Active Sessions' AND group_id=2 AND ROWNUM=1;
SELECT 'KEYVAL max_tbs_pct_used=' ||
       NVL(TO_CHAR(MAX(ROUND(100*(alloc-free)/alloc,1))),'NULL')
FROM (
  SELECT df.tablespace_name,
         SUM(df.bytes) alloc,
         NVL((SELECT SUM(bytes) FROM dba_free_space f WHERE f.tablespace_name=df.tablespace_name),0) free
  FROM dba_data_files df GROUP BY df.tablespace_name
);
SET HEADING ON

PROMPT === autonomous_db_monitoring.sql complete ===
