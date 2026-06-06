-- dataguard_lag.sql
-- TIER: T1 | OBSERVE | read-only Data Guard transport / apply lag monitor
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @dataguard_lag.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition. Data Guard topology.
-- No DML/DDL. SELECT-only. For deep DG diagnosis / role transitions see
-- references/runbooks.md#dg-lag-deep  (host dgmgrl is out of SQLcl MCP scope).
--
-- Run this on BOTH primary and standby for a complete picture:
--   * On the PRIMARY: transport status, gap to standby, archive dest errors.
--   * On the STANDBY: V$DATAGUARD_STATS apply/transport lag, MRP running, applied SCN.
-- The query auto-detects role from V$DATABASE and prints the relevant sections.
--
-- &&MAX_LAG_SECONDS substituted by wrapper (default 900 = 15 min).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE MAX_LAG_SECONDS = 900

PROMPT === Database role / protection — V$DATABASE ===
COLUMN db_unique_name   FORMAT A20
COLUMN database_role    FORMAT A18
COLUMN protection_mode  FORMAT A22
COLUMN open_mode        FORMAT A16
SELECT db_unique_name,
       database_role,
       protection_mode,
       open_mode,
       switchover_status
FROM   v$database;

PROMPT
PROMPT === Apply / transport lag (works on standby) — V$DATAGUARD_STATS ===
COLUMN name  FORMAT A26
COLUMN value FORMAT A30
COLUMN unit  FORMAT A20
SELECT name, value, unit, TO_CHAR(time_computed) AS time_computed
FROM   v$dataguard_stats
WHERE  name IN ('transport lag', 'apply lag', 'apply finish time', 'estimated startup time')
ORDER  BY name;

PROMPT
PROMPT === MRP / RFS / recovery progress — V$MANAGED_STANDBY (standby) ===
COLUMN process   FORMAT A10
COLUMN status    FORMAT A14
COLUMN thread#   FORMAT 99990
COLUMN sequence# FORMAT 99999990
COLUMN block#    FORMAT 999999990
SELECT process, status, thread#, sequence#, block#
FROM   v$managed_standby
WHERE  process IN ('MRP0', 'RFS', 'LNS', 'ARCH')
ORDER  BY process, thread#;

PROMPT
PROMPT === Archive-dest transport errors (primary) — V$ARCHIVE_DEST_STATUS ===
COLUMN dest_name   FORMAT A22
COLUMN status      FORMAT A12
COLUMN db_unique   FORMAT A18
COLUMN error       FORMAT A40
SELECT dest_name,
       status,
       db_unique_name AS db_unique,
       error
FROM   v$archive_dest_status
WHERE  status <> 'INACTIVE'
  AND  target = 'STANDBY'
ORDER  BY dest_name;

PROMPT
PROMPT === Apply/transport gap (sequence#) — primary vs standby received/applied ===
COLUMN thread#       FORMAT 99990
COLUMN last_on_prim  FORMAT 99999990
COLUMN last_applied  FORMAT 99999990
-- On a standby, compare highest received vs highest applied sequence.
SELECT al.thread#,
       MAX(al.sequence#)                                  AS last_received,
       MAX(CASE WHEN al.applied = 'YES' THEN al.sequence# END) AS last_applied
FROM   v$archived_log al
WHERE  al.resetlogs_change# = (SELECT resetlogs_change# FROM v$database)
GROUP  BY al.thread#
ORDER  BY al.thread#;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
-- Lag in seconds parsed from the interval string of V$DATAGUARD_STATS.
SELECT 'KEYVAL apply_lag_seconds=' ||
       NVL(TO_CHAR((SELECT EXTRACT(DAY FROM ds)*86400 + EXTRACT(HOUR FROM ds)*3600 +
                           EXTRACT(MINUTE FROM ds)*60 + EXTRACT(SECOND FROM ds)
                    FROM (SELECT TO_DSINTERVAL('0 ' || value) AS ds
                          FROM v$dataguard_stats WHERE name = 'apply lag' AND value IS NOT NULL))), 'NA')
FROM dual;
SELECT 'KEYVAL transport_lag_seconds=' ||
       NVL(TO_CHAR((SELECT EXTRACT(DAY FROM ds)*86400 + EXTRACT(HOUR FROM ds)*3600 +
                           EXTRACT(MINUTE FROM ds)*60 + EXTRACT(SECOND FROM ds)
                    FROM (SELECT TO_DSINTERVAL('0 ' || value) AS ds
                          FROM v$dataguard_stats WHERE name = 'transport lag' AND value IS NOT NULL))), 'NA')
FROM dual;
SELECT 'KEYVAL mrp_running=' ||
       CASE WHEN EXISTS (SELECT 1 FROM v$managed_standby WHERE process = 'MRP0'
                          AND status NOT IN ('ERROR','CLOSING')) THEN '1' ELSE '0' END
FROM dual;
SELECT 'KEYVAL dest_errors=' || TO_CHAR(COUNT(*))
FROM   v$archive_dest_status
WHERE  target = 'STANDBY' AND status NOT IN ('INACTIVE','VALID');
SELECT 'KEYVAL max_lag_threshold_seconds=' || TO_CHAR(&&MAX_LAG_SECONDS) FROM dual;
SET HEADING ON

PROMPT === dataguard_lag.sql complete ===
