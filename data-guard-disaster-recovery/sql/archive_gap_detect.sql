-- archive_gap_detect.sql
-- TIER: T1 | OBSERVE | read-only detection of archive/redo gaps on a standby
-- Run via SQLcl saved connection dba_ai_conn:  @archive_gap_detect.sql
-- Runs on Oracle 19c and 23ai, EE, Data Guard. No DML/DDL. No secrets.
--
-- Run this ON THE STANDBY. It reports any sequence gap that is blocking apply,
-- plus the received-vs-applied watermark per thread. The archive_gap_resolution
-- wrapper uses the KEYVAL gap_count to decide whether to attempt FAL/manual fetch.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Role check — V$DATABASE ===
COLUMN db_unique_name FORMAT A20
COLUMN database_role  FORMAT A18
SELECT db_unique_name, database_role FROM v$database;

PROMPT
PROMPT === Detected gaps — V$ARCHIVE_GAP ===
PROMPT (rows here = redo the standby is missing and cannot fetch automatically yet)
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN low_seq   FORMAT 99999990 HEADING 'LOW_SEQ#'
COLUMN high_seq  FORMAT 99999990 HEADING 'HIGH_SEQ#'
SELECT thread#        AS thread_no,
       low_sequence#  AS low_seq,
       high_sequence# AS high_seq
FROM   v$archive_gap
ORDER  BY thread#;

PROMPT
PROMPT === FAL / fetch configuration — V$PARAMETER ===
COLUMN name  FORMAT A24
COLUMN value FORMAT A80
SELECT name, value
FROM   v$parameter
WHERE  name IN ('fal_server','fal_client','log_archive_config','standby_file_management')
ORDER  BY name;

PROMPT
PROMPT === Received vs applied watermark per thread — V$ARCHIVED_LOG ===
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN last_received FORMAT 99999990
COLUMN last_applied  FORMAT 99999990
COLUMN unapplied     FORMAT 99999990
SELECT r.thread# AS thread_no,
       r.last_seq AS last_received,
       a.last_seq AS last_applied,
       (r.last_seq - a.last_seq) AS unapplied
FROM   (SELECT thread#, MAX(sequence#) last_seq FROM v$archived_log GROUP BY thread#) r
JOIN   (SELECT thread#, MAX(sequence#) last_seq FROM v$archived_log WHERE applied='YES' GROUP BY thread#) a
ON     r.thread# = a.thread#
ORDER  BY r.thread#;

PROMPT
PROMPT === Recent gap-related messages — V$DATAGUARD_STATUS ===
COLUMN ts      FORMAT A20
COLUMN message FORMAT A130
SELECT TO_CHAR(timestamp,'YYYY-MM-DD HH24:MI:SS') AS ts, message
FROM   v$dataguard_status
WHERE  (message LIKE '%gap%' OR message LIKE '%Gap%' OR message LIKE '%FAL%')
  AND  timestamp > SYSDATE - 2
ORDER  BY timestamp DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL gap_count=' || TO_CHAR(COUNT(*)) FROM v$archive_gap;
SELECT 'KEYVAL fal_server=' || NVL(MAX(value),'UNSET')
FROM v$parameter WHERE name = 'fal_server';
SELECT 'KEYVAL standby_file_management=' || NVL(MAX(value),'UNSET')
FROM v$parameter WHERE name = 'standby_file_management';
SET HEADING ON

PROMPT === archive_gap_detect.sql complete ===
