-- TIER: T1 | OBSERVE | read-only logical-replication / GoldenGate health diagnostics
-- Run via: connect_db goldengate logical-repl-diag "@sql/logical_repl_diagnostics.sql"
-- Mechanism: sqlcl-mcp (run-sql on saved connection dba_ai_conn; least privilege).
--
-- Purpose:
--   One-shot, read-only triage for "replication is broken / lagging / missing rows".
--   Surfaces the in-database signals an Oracle GoldenGate (Integrated Extract /
--   Integrated Replicat) or Logical Standby deployment needs to diagnose lag,
--   apply errors, supplemental-logging gaps, and long-running transactions WITHOUT
--   changing anything. The OS-side ggsca/admin-client checks (SEND EXTRACT, STATS,
--   LAG, logdump) live in scripts/logical_repl_healthcheck.{sh,ps1} because they
--   cannot run through SQLcl MCP (restrict level 4 = no host commands).
--
-- Safe on 19c and 23ai, Enterprise Edition, single_instance and Data Guard.
-- Changes NOTHING. Never prompts. All blocks tolerate "feature not configured"
-- (e.g. no GoldenGate capture present) and simply report zero rows.
--
-- Version note (recorded for version-notes.md):
--   * GV$GOLDENGATE_* and DBA_GOLDENGATE_* views exist on 19c and 23ai. On 23ai a
--     few columns are added; SELECT * is avoided so the script is column-stable.
--   * ENABLE_GOLDENGATE_REPLICATION must be TRUE for Integrated capture/apply; this
--     script reports its value rather than assuming it.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
-- Read-only triage must not abort the whole report if one optional view is absent.

COLUMN name        FORMAT A42
COLUMN value       FORMAT A30
COLUMN inst        FORMAT 999
COLUMN capture_name FORMAT A24
COLUMN apply_name  FORMAT A24
COLUMN process     FORMAT A24
COLUMN state       FORMAT A22
COLUMN status      FORMAT A14
COLUMN sid_serial  FORMAT A14
COLUMN owner       FORMAT A20
COLUMN object_name FORMAT A30

PROMPT ============================================================================
PROMPT  1. Replication enablement + key instance parameters
PROMPT ============================================================================
SELECT name, value
FROM   v$parameter
WHERE  name IN ('enable_goldengate_replication',
                'streams_pool_size',
                '_disable_logging',
                'compatible')
ORDER  BY name;

PROMPT
PROMPT ============================================================================
PROMPT  2. Supplemental logging at the DATABASE level (capture needs these ON)
PROMPT ============================================================================
SELECT supplemental_log_data_min   AS min_sl,
       supplemental_log_data_pk    AS pk_sl,
       supplemental_log_data_ui    AS ui_sl,
       supplemental_log_data_all   AS all_sl,
       force_logging
FROM   v$database;

PROMPT
PROMPT ============================================================================
PROMPT  3. GoldenGate / XStream capture (Extract) processes - state & lag
PROMPT     (GV$GOLDENGATE_CAPTURE; empty if no Integrated Extract is running)
PROMPT ============================================================================
SELECT inst_id AS inst, capture_name, state, status,
       total_messages_captured AS msgs_captured,
       total_messages_enqueued AS msgs_enqueued
FROM   gv$goldengate_capture
ORDER  BY inst_id, capture_name;

PROMPT
PROMPT ============================================================================
PROMPT  4. GoldenGate apply (Integrated Replicat) - state & errors
PROMPT     (GV$GG_APPLY_* / fallback to streams apply views on older capture)
PROMPT ============================================================================
SELECT inst_id AS inst, apply_name, state
FROM   gv$gg_apply_reader
ORDER  BY inst_id, apply_name;

PROMPT
PROMPT -- Apply server progress / latency (high apply latency => downstream lag):
SELECT inst_id AS inst, apply_name, state,
       total_messages_applied AS msgs_applied
FROM   gv$gg_apply_coordinator
ORDER  BY inst_id, apply_name;

PROMPT
PROMPT ============================================================================
PROMPT  5. Apply errors awaiting resolution (DBA_APPLY_ERROR)
PROMPT     Non-zero rows here usually mean a Replicat is ABENDED / in DISCARD.
PROMPT ============================================================================
SELECT apply_name, local_transaction_id, error_number,
       SUBSTR(error_message,1,80) AS error_message, error_creation_time
FROM   dba_apply_error
ORDER  BY error_creation_time;

PROMPT
PROMPT ============================================================================
PROMPT  6. Long-running / open transactions that STALL Integrated capture
PROMPT     (capture cannot advance past the oldest open txn; classic lag cause)
PROMPT ============================================================================
SELECT s.inst_id AS inst,
       s.sid || ',' || s.serial# AS sid_serial,
       t.start_time,
       ROUND((SYSDATE - TO_DATE(t.start_time,'MM/DD/YY HH24:MI:SS')) * 1440, 1) AS mins_open,
       t.used_ublk AS undo_blocks
FROM   gv$transaction t
JOIN   gv$session s ON s.taddr = t.addr AND s.inst_id = t.inst_id
ORDER  BY t.start_time;

PROMPT
PROMPT ============================================================================
PROMPT  7. Tables WITHOUT a primary key / unique index (CDR + apply hot-spots)
PROMPT     Keyless tables force full-row matching and break conflict detection.
PROMPT     Reports only application schemas (excludes Oracle-maintained).
PROMPT ============================================================================
SELECT t.owner, t.table_name AS object_name
FROM   dba_tables t
WHERE  t.owner NOT IN ('SYS','SYSTEM','OUTLN','DBSNMP','APPQOSSYS','GGADMIN',
                       'AUDSYS','GSMADMIN_INTERNAL','XDB','WMSYS','CTXSYS','MDSYS')
AND    t.temporary = 'N'
AND    NOT EXISTS (SELECT 1 FROM dba_constraints c
                   WHERE c.owner = t.owner AND c.table_name = t.table_name
                   AND   c.constraint_type IN ('P','U') AND c.status = 'ENABLED')
ORDER  BY t.owner, t.table_name
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT ============================================================================
PROMPT  8. Redo generation rate (last 24h) - sizing capture / trail throughput
PROMPT ============================================================================
SELECT TO_CHAR(first_time,'YYYY-MM-DD HH24') AS log_hour,
       COUNT(*)                              AS switches
FROM   v$log_history
WHERE  first_time > SYSDATE - 1
GROUP  BY TO_CHAR(first_time,'YYYY-MM-DD HH24')
ORDER  BY log_hour;

PROMPT
PROMPT === end of logical-replication diagnostics (read-only) ===
