-- health_check.sql
-- TIER: T1 | OBSERVE | read-only standard DBA health check report
-- Run via SQLcl saved connection dba_ai_conn:  @health_check.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines are machine-parseable for the wrapper.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Instance / database status — V$INSTANCE / V$DATABASE ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A28
COLUMN db_status     FORMAT A12
COLUMN db_role       FORMAT A18
COLUMN open_mode     FORMAT A20
COLUMN log_mode      FORMAT A14
SELECT i.instance_name                         AS instance_name,
       i.host_name                             AS host_name,
       i.status                                AS db_status,
       d.database_role                         AS db_role,
       d.open_mode                             AS open_mode,
       d.log_mode                              AS log_mode,
       i.version                               AS version
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Tablespace space usage (top 25 by pct used) — DBA_TABLESPACE_USAGE_METRICS ===
COLUMN tablespace_name FORMAT A30
COLUMN used_pct        FORMAT 990.99
COLUMN used_gb         FORMAT 999990.99
COLUMN alloc_gb        FORMAT 999990.99
SELECT m.tablespace_name                                          AS tablespace_name,
       ROUND(m.used_percent, 2)                                   AS used_pct,
       ROUND(m.used_space  * t.block_size / 1073741824, 2)        AS used_gb,
       ROUND(m.tablespace_size * t.block_size / 1073741824, 2)    AS alloc_gb
FROM   dba_tablespace_usage_metrics m
       JOIN dba_tablespaces t ON t.tablespace_name = m.tablespace_name
ORDER  BY m.used_percent DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Invalid objects by owner/type — DBA_OBJECTS ===
COLUMN owner       FORMAT A24
COLUMN object_type FORMAT A20
COLUMN cnt         FORMAT 99999990
SELECT owner, object_type, COUNT(*) AS cnt
FROM   dba_objects
WHERE  status = 'INVALID'
GROUP  BY owner, object_type
ORDER  BY cnt DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Recyclebin space — DBA_RECYCLEBIN ===
COLUMN owner FORMAT A24
SELECT owner, COUNT(*) AS objects,
       ROUND(SUM(space) * (SELECT value FROM v$parameter WHERE name='db_block_size') / 1073741824, 3) AS gb
FROM   dba_recyclebin
GROUP  BY owner
ORDER  BY gb DESC NULLS LAST
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Active alerts (warning/critical) — V$ALERT (DBA_OUTSTANDING_ALERTS where available) ===
COLUMN reason FORMAT A60
COLUMN object_name FORMAT A30
BEGIN NULL; END;
/
SELECT object_name, message_type, reason
FROM   dba_outstanding_alerts
ORDER  BY creation_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Data Guard / standby apply lag (if any) — V$DATAGUARD_STATS ===
COLUMN name  FORMAT A24
COLUMN value FORMAT A30
COLUMN unit  FORMAT A24
SELECT name, value, unit FROM v$dataguard_stats
WHERE  name IN ('transport lag','apply lag');

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*)) FROM dba_objects WHERE status='INVALID';
SELECT 'KEYVAL tablespaces_over_85pct=' || TO_CHAR(COUNT(*))
FROM   dba_tablespace_usage_metrics WHERE used_percent > 85;
SELECT 'KEYVAL tablespaces_over_95pct=' || TO_CHAR(COUNT(*))
FROM   dba_tablespace_usage_metrics WHERE used_percent > 95;
SELECT 'KEYVAL recyclebin_objects=' || TO_CHAR(COUNT(*)) FROM dba_recyclebin;
SELECT 'KEYVAL outstanding_alerts=' || TO_CHAR(COUNT(*)) FROM dba_outstanding_alerts;
SELECT 'KEYVAL db_open_mode=' || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL db_role=' || REPLACE(database_role,' ','_') FROM v$database;
SET HEADING ON

PROMPT === health_check.sql complete ===
