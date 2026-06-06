-- standby_apply_status.sql
-- TIER: T1 | OBSERVE | read-only standby Redo Apply (MRP) status report
-- Run via SQLcl saved connection dba_ai_conn:  @standby_apply_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition, Data Guard topology.
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- Purpose: answer "is redo apply running and healthy on this standby?"
--   * Is this a (physical) standby? What open mode (MOUNTED vs READ ONLY WITH APPLY = ADG)?
--   * Is the MRP (Managed Recovery Process) running and at what sequence?
--   * Any apply errors / nologging / corruption flags?
-- On a PRIMARY most of these are empty by design; the role line tells you so.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Role / open mode / apply intent — V$DATABASE ===
COLUMN db_unique_name FORMAT A20
COLUMN database_role  FORMAT A18
COLUMN open_mode      FORMAT A22
COLUMN guard_status   FORMAT A12
SELECT db_unique_name,
       database_role,
       open_mode,
       guard_status
FROM   v$database;

PROMPT
PROMPT === Is Managed Recovery (Redo Apply / MRP) running? — V$MANAGED_STANDBY ===
PROMPT (MRP0 in APPLYING_LOG or WAIT_FOR_LOG => apply is up. No MRP row => apply is STOPPED.)
COLUMN process     FORMAT A12
COLUMN status      FORMAT A16
COLUMN thread_no   FORMAT 9990 HEADING 'THR'
COLUMN sequence_no FORMAT 99999990 HEADING 'SEQ#'
COLUMN block_no    FORMAT 99999990 HEADING 'BLOCK#'
COLUMN blocks      FORMAT 99999990
SELECT process,
       status,
       thread#   AS thread_no,
       sequence# AS sequence_no,
       block#    AS block_no,
       blocks
FROM   v$managed_standby
WHERE  process LIKE 'MRP%'
ORDER  BY thread#;

PROMPT
PROMPT === Recovery progress / mode — V$RECOVERY_PROGRESS + V$DATABASE recovery columns ===
COLUMN item  FORMAT A28
COLUMN units FORMAT A14
COLUMN sofar FORMAT 999999999990
COLUMN total FORMAT 999999999990
SELECT item, units, sofar, total
FROM   v$recovery_progress
WHERE  item IN ('Active Apply Rate','Average Apply Rate','Redo Applied',
                'Last Applied Redo','Apply Time per Log','Log Files')
ORDER  BY item;

PROMPT
PROMPT === Apply gaps / archive gaps seen by this standby — V$ARCHIVE_GAP ===
PROMPT (any rows here = a real gap blocking apply; resolve before continuing)
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN low_seq   FORMAT 99999990 HEADING 'LOW_SEQ#'
COLUMN high_seq  FORMAT 99999990 HEADING 'HIGH_SEQ#'
SELECT thread#       AS thread_no,
       low_sequence# AS low_seq,
       high_sequence# AS high_seq
FROM   v$archive_gap
ORDER  BY thread#;

PROMPT
PROMPT === Last 10 apply / receive events — V$DATAGUARD_STATUS ===
COLUMN severity  FORMAT A12
COLUMN ts        FORMAT A20
COLUMN message   FORMAT A120
SELECT severity,
       TO_CHAR(timestamp,'YYYY-MM-DD HH24:MI:SS') AS ts,
       message
FROM   v$dataguard_status
WHERE  timestamp > SYSDATE - 1
ORDER  BY timestamp DESC
FETCH FIRST 10 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL open_mode=' || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL mrp_running=' ||
       CASE WHEN COUNT(*) > 0 THEN 'YES' ELSE 'NO' END
FROM   v$managed_standby
WHERE  process LIKE 'MRP%' AND status IN ('APPLYING_LOG','WAIT_FOR_LOG','WAIT_FOR_GAP');
SELECT 'KEYVAL mrp_status=' ||
       NVL(MAX(status),'NONE')
FROM   v$managed_standby WHERE process LIKE 'MRP%';
SELECT 'KEYVAL max_applied_seq=' ||
       NVL(TO_CHAR(MAX(sequence#)),'NULL')
FROM   v$managed_standby WHERE process LIKE 'MRP%';
SELECT 'KEYVAL archive_gaps=' || TO_CHAR(COUNT(*)) FROM v$archive_gap;
SELECT 'KEYVAL apply_errors_24h=' || TO_CHAR(COUNT(*))
FROM   v$dataguard_status
WHERE  severity IN ('Error','Fatal') AND timestamp > SYSDATE - 1;
SET HEADING ON

PROMPT === standby_apply_status.sql complete ===
