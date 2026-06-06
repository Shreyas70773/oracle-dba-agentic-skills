-- dg_apply_lag.sql
-- TIER: T1 | OBSERVE | read-only apply/transport lag + gap focus (standby)
-- Run via SQLcl saved connection dba_ai_conn:  @dg_apply_lag.sql
-- Runs on Oracle 19c and 23ai, EE. No DML/DDL. No secrets.
-- Purpose: a tight, alerting-friendly view of how far behind the standby is and
-- whether redo transport is healthy. Run on the STANDBY (lag stats are populated
-- there). KEYVAL lines are emitted for threshold checks in dg_health.sh / .ps1.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Role / open mode (confirm this is a standby) — V$DATABASE ===
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A20
SELECT db_unique_name, database_role, open_mode FROM v$database;

PROMPT
PROMPT === Lag metrics — V$DATAGUARD_STATS ===
COLUMN name  FORMAT A24
COLUMN value FORMAT A28
COLUMN unit  FORMAT A28
SELECT name, value, unit, time_computed, datum_time
FROM   v$dataguard_stats
ORDER  BY name;

PROMPT
PROMPT === Last applied vs last received sequence per thread — V$ARCHIVED_LOG ===
COLUMN thread#  FORMAT 9999
COLUMN last_received  FORMAT 99999999
COLUMN last_applied   FORMAT 99999999
COLUMN seq_gap        FORMAT 99999999
SELECT received.thread#                                AS thread#,
       received.last_seq                               AS last_received,
       applied.last_seq                                AS last_applied,
       (received.last_seq - applied.last_seq)          AS seq_gap
FROM   (SELECT thread#, MAX(sequence#) last_seq
        FROM v$archived_log WHERE registrar='RFS' OR applied IS NOT NULL GROUP BY thread#) received,
       (SELECT thread#, MAX(sequence#) last_seq
        FROM v$archived_log WHERE applied='YES' GROUP BY thread#) applied
WHERE  received.thread# = applied.thread#
ORDER  BY received.thread#;

PROMPT
PROMPT === Redo transport health (run on primary for LNS/dest detail) — V$ARCHIVE_DEST_STATUS ===
COLUMN dest_name FORMAT A22
COLUMN status    FORMAT A12
COLUMN error     FORMAT A40
SELECT dest_id, dest_name, status, gap_status, error
FROM   v$archive_dest_status
WHERE  status <> 'INACTIVE' AND target = 'STANDBY'
ORDER  BY dest_id;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL apply_lag_text='     || NVL(REPLACE(value,' ','_'),'NULL')
FROM   v$dataguard_stats WHERE name='apply lag';
SELECT 'KEYVAL transport_lag_text=' || NVL(REPLACE(value,' ','_'),'NULL')
FROM   v$dataguard_stats WHERE name='transport lag';
SELECT 'KEYVAL apply_lag_sec=' ||
       NVL(TO_CHAR(EXTRACT(DAY    FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 86400 +
                   EXTRACT(HOUR   FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 3600 +
                   EXTRACT(MINUTE FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 60 +
                   EXTRACT(SECOND FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||''))), 'NA')
FROM   v$dataguard_stats WHERE name='apply lag' AND value IS NOT NULL;
SELECT 'KEYVAL archive_gaps=' || TO_CHAR(COUNT(*)) FROM v$archive_gap;
SET HEADING ON

PROMPT === dg_apply_lag.sql complete ===
