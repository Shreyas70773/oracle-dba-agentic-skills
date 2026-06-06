-- flashback_transaction_report.sql
-- TIER: T1 | OBSERVE | preview a transaction + its dependents before backing it out (read-only)
-- Run via: connect_db flashback fb-txn-report "DEFINE FB_XID=... @sql/flashback_transaction_report.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem. No DML/DDL.
--
-- This is the DRY-RUN companion to flashback_transaction_backout.sql. It uses
-- FLASHBACK_TRANSACTION_QUERY to show exactly what a transaction did (and what undo SQL
-- would reverse it) so an operator can review BEFORE the T2 backout executes.
--
-- Preconditions (verified by the wrapper precheck):
--   * Supplemental logging is required for TRANSACTION_BACKOUT to work later:
--       ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;
--       ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (PRIMARY KEY) COLUMNS;
--     This report flags whether it is enabled (it does NOT enable it — that is a separate,
--     deliberate DBA action, see the wrapper / runbook note).
--   * FLASHBACK and SELECT ANY TRANSACTION privileges on dba_ai_conn (granted out of band).
--
-- Caller DEFINEs:
--   DEFINE FB_XID = <transaction id>   -- e.g. '0A000C00B8030000' (from VERSIONS_XID in flashback_query)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 200
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Supplemental logging (REQUIRED for TRANSACTION_BACKOUT) ===
COLUMN supplemental_log_data_min FORMAT A8 HEADING 'MIN'
COLUMN supplemental_log_data_pk  FORMAT A8 HEADING 'PK'
COLUMN supplemental_log_data_ui  FORMAT A8 HEADING 'UI'
SELECT supplemental_log_data_min,
       supplemental_log_data_pk,
       supplemental_log_data_ui
FROM   v$database;

PROMPT
PROMPT === Transaction detail & UNDO SQL — FLASHBACK_TRANSACTION_QUERY (read-only) ===
PROMPT === OPERATION/TABLE_NAME = what it changed ; UNDO_SQL = what backing it out would run ===
COLUMN operation     FORMAT A10
COLUMN table_owner   FORMAT A16
COLUMN table_name    FORMAT A28
COLUMN undo_sql      FORMAT A120 WORD_WRAPPED
SELECT operation,
       table_owner,
       table_name,
       undo_sql
FROM   flashback_transaction_query
WHERE  xid = HEXTORAW('&FB_XID')
ORDER  BY undo_change#
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Machine-parseable summary ===
SET HEADING OFF
SELECT 'KEYVAL txn_changes=' || TO_CHAR(COUNT(*))
FROM   flashback_transaction_query
WHERE  xid = HEXTORAW('&FB_XID');
SELECT 'KEYVAL supplemental_min=' || supplemental_log_data_min FROM v$database;
SET HEADING ON

PROMPT === To back this out (T2), run flashback_transaction with --execute and the same XID. ===
PROMPT === flashback_transaction_report.sql complete ===
