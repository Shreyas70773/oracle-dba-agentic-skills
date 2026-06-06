-- process_status.sql
-- TIER: T1 | OBSERVE | read-only Extract/Replicat process status from the DB dictionary
-- Run via SQLcl saved connection dba_ai_conn:  @process_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- This is the IN-DATABASE view of GoldenGate. It complements the host-side
-- ggsci/adminclient "INFO ALL" report (scripts/process_monitor.{sh,ps1}) which the
-- SQLcl MCP server cannot run (restrict level 4 = no host commands).
-- For classic capture (Integrated Extract / Integrated Replicat) the DB exposes
-- the apply/capture state through GoldenGate dictionary + V$ views.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === GoldenGate processes registered in this DB (capture + apply) — DBA_GOLDENGATE_* ===
-- DBA_CAPTURE / DBA_APPLY underpin Integrated Extract / Integrated Replicat.
COLUMN component   FORMAT A28
COLUMN ggtype      FORMAT A14
COLUMN status      FORMAT A14
COLUMN extra       FORMAT A60
SELECT capture_name                              AS component,
       'INTEG_EXTRACT'                           AS ggtype,
       status                                    AS status,
       'queue=' || queue_name                    AS extra
FROM   dba_capture
UNION ALL
SELECT apply_name                                AS component,
       'INTEG_REPLICAT'                          AS ggtype,
       status                                    AS status,
       'apply_user=' || apply_user               AS extra
FROM   dba_apply
ORDER  BY ggtype, component;

PROMPT
PROMPT === Integrated capture detail — V$GOLDENGATE_CAPTURE (19c & 23ai) ===
COLUMN capture_name FORMAT A28
COLUMN state        FORMAT A26
COLUMN total_msgs   FORMAT 999999999990
SELECT capture_name                              AS capture_name,
       state                                     AS state,
       total_messages_captured                   AS total_msgs,
       TO_CHAR(capture_time,'YYYY-MM-DD HH24:MI:SS') AS capture_time
FROM   v$goldengate_capture
ORDER  BY capture_name;

PROMPT
PROMPT === Apply / Replicat server state — GV$GG_APPLY_* (19c & 23ai) ===
COLUMN reader_state FORMAT A20
COLUMN coord_state  FORMAT A20
SELECT inst_id                                   AS inst_id,
       (SELECT state FROM gv$gg_apply_reader r WHERE r.inst_id = c.inst_id AND ROWNUM = 1) AS reader_state,
       state                                     AS coord_state
FROM   gv$gg_apply_coordinator c
ORDER  BY inst_id;

PROMPT
PROMPT === Abended / errored apply state (last error) — DBA_APPLY_ERROR (head) ===
COLUMN apply_name      FORMAT A26
COLUMN error_number    FORMAT 99999990
COLUMN error_message   FORMAT A70
SELECT apply_name                                AS apply_name,
       error_number                              AS error_number,
       SUBSTR(error_message,1,70)                AS error_message,
       TO_CHAR(error_creation_time,'YYYY-MM-DD HH24:MI') AS err_time
FROM   dba_apply_error
ORDER  BY error_creation_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL capture_count=' || TO_CHAR(COUNT(*)) FROM dba_capture;
SELECT 'KEYVAL apply_count='   || TO_CHAR(COUNT(*)) FROM dba_apply;
SELECT 'KEYVAL capture_not_enabled=' || TO_CHAR(COUNT(*))
  FROM dba_capture WHERE status <> 'ENABLED';
SELECT 'KEYVAL apply_not_enabled=' || TO_CHAR(COUNT(*))
  FROM dba_apply WHERE status <> 'ENABLED';
SELECT 'KEYVAL apply_errors=' || TO_CHAR(COUNT(*)) FROM dba_apply_error;
SET HEADING ON

PROMPT === process_status.sql complete ===
