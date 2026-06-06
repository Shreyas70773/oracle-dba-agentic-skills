-- dg_lag_monitor.sql
-- TIER: T1 | OBSERVE | read-only Data Guard transport + apply lag report
-- Run via SQLcl saved connection dba_ai_conn:  @dg_lag_monitor.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition, Data Guard topology.
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- Run this on EITHER role:
--   * On the STANDBY it reports real apply/transport lag from V$DATAGUARD_STATS
--     (the authoritative source — lag is computed where redo is applied).
--   * On the PRIMARY it reports transport status to each destination and the
--     standby/recovery picture it can see; apply lag is only meaningful on the
--     standby, so on a primary those rows may be NULL/absent.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Database role / open mode / protection — V$DATABASE ===
COLUMN db_unique_name   FORMAT A20
COLUMN database_role    FORMAT A18
COLUMN open_mode        FORMAT A20
COLUMN protection_mode  FORMAT A22
COLUMN protection_level FORMAT A22
COLUMN switchover_status FORMAT A22
SELECT db_unique_name,
       database_role,
       open_mode,
       protection_mode,
       protection_level,
       switchover_status
FROM   v$database;

PROMPT
PROMPT === Data Guard lag (apply + transport) — V$DATAGUARD_STATS ===
PROMPT (authoritative on the STANDBY; HH24:MI:SS interval form)
COLUMN name      FORMAT A22
COLUMN value     FORMAT A22
COLUMN unit      FORMAT A28
COLUMN time_computed FORMAT A22
COLUMN datum_time    FORMAT A22
SELECT name,
       value,
       unit,
       time_computed,
       datum_time
FROM   v$dataguard_stats
WHERE  name IN ('transport lag','apply lag','apply finish time',
                'estimated startup time','standby has been open')
ORDER  BY name;

PROMPT
PROMPT === Transport destinations (LOG_ARCHIVE_DEST_n) — V$ARCHIVE_DEST_STATUS ===
PROMPT (run on PRIMARY to see redo shipping health to each standby)
COLUMN dest_id      FORMAT 9990
COLUMN dest_name    FORMAT A22
COLUMN status       FORMAT A12
COLUMN type         FORMAT A12
COLUMN database_mode FORMAT A16
COLUMN recovery_mode FORMAT A22
COLUMN destination  FORMAT A24
COLUMN error        FORMAT A30
SELECT dest_id,
       dest_name,
       status,
       type,
       database_mode,
       recovery_mode,
       destination,
       error
FROM   v$archive_dest_status
WHERE  status <> 'INACTIVE'
ORDER  BY dest_id;

PROMPT
PROMPT === Apply progress (MRP / redo apply) — V$MANAGED_STANDBY (19c) / V$DATAGUARD_PROCESS (23ai) ===
PROMPT (V$MANAGED_STANDBY still present in 23ai but V$DATAGUARD_PROCESS is preferred there)
COLUMN process   FORMAT A12
COLUMN status    FORMAT A14
COLUMN client_p  FORMAT A12 HEADING 'CLIENT'
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN sequence_no FORMAT 99999990 HEADING 'SEQ#'
COLUMN block_no  FORMAT 99999990 HEADING 'BLOCK#'
SELECT process,
       status,
       client_process AS client_p,
       thread#        AS thread_no,
       sequence#      AS sequence_no,
       block#         AS block_no
FROM   v$managed_standby
WHERE  process LIKE 'MRP%' OR process LIKE 'RFS%' OR process LIKE 'ARC%'
ORDER  BY process, thread#;

PROMPT
PROMPT === Last received vs last applied sequence per thread — V$ARCHIVED_LOG ===
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN last_received FORMAT 99999990
COLUMN last_applied  FORMAT 99999990
COLUMN gap_seqs      FORMAT 99999990 HEADING 'UNAPPLIED'
SELECT received.thread# AS thread_no,
       received.last_seq AS last_received,
       applied.last_seq  AS last_applied,
       (received.last_seq - applied.last_seq) AS gap_seqs
FROM   (SELECT thread#, MAX(sequence#) last_seq
        FROM v$archived_log WHERE registrar = 'RFS' OR dest_id = 1
        GROUP BY thread#) received
JOIN   (SELECT thread#, MAX(sequence#) last_seq
        FROM v$archived_log WHERE applied = 'YES'
        GROUP BY thread#) applied
ON     received.thread# = applied.thread#
ORDER  BY received.thread#;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL protection_level=' || REPLACE(protection_level,' ','_') FROM v$database;
SELECT 'KEYVAL transport_lag=' ||
       NVL(MAX(value),'NULL')
FROM   v$dataguard_stats WHERE name = 'transport lag';
SELECT 'KEYVAL apply_lag=' ||
       NVL(MAX(value),'NULL')
FROM   v$dataguard_stats WHERE name = 'apply lag';
-- transport/apply lag in seconds (parse the interval into seconds for thresholds)
SELECT 'KEYVAL apply_lag_seconds=' ||
       NVL(TO_CHAR(
         EXTRACT(DAY    FROM TO_DSINTERVAL('0 '||MAX(value))) * 86400 +
         EXTRACT(HOUR   FROM TO_DSINTERVAL('0 '||MAX(value))) * 3600 +
         EXTRACT(MINUTE FROM TO_DSINTERVAL('0 '||MAX(value))) * 60 +
         EXTRACT(SECOND FROM TO_DSINTERVAL('0 '||MAX(value)))), 'NULL')
FROM   v$dataguard_stats WHERE name = 'apply lag';
SELECT 'KEYVAL transport_lag_seconds=' ||
       NVL(TO_CHAR(
         EXTRACT(DAY    FROM TO_DSINTERVAL('0 '||MAX(value))) * 86400 +
         EXTRACT(HOUR   FROM TO_DSINTERVAL('0 '||MAX(value))) * 3600 +
         EXTRACT(MINUTE FROM TO_DSINTERVAL('0 '||MAX(value))) * 60 +
         EXTRACT(SECOND FROM TO_DSINTERVAL('0 '||MAX(value)))), 'NULL')
FROM   v$dataguard_stats WHERE name = 'transport lag';
SELECT 'KEYVAL dest_in_error=' || TO_CHAR(COUNT(*))
FROM   v$archive_dest_status
WHERE  status = 'ERROR';
SET HEADING ON

PROMPT === dg_lag_monitor.sql complete ===
