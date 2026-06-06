-- TIER: T1 | OBSERVE | read-only supplemental-logging readiness gate for capture/CDR
-- Run via: connect_db goldengate suppl-log-check "<preamble> @sql/supplemental_log_check.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn).
--
-- Purpose:
--   GoldenGate Integrated Extract and Conflict Detection & Resolution (CDR) require
--   adequate supplemental logging so the redo stream carries the key (and, for CDR,
--   the before-image) columns. This script is used as a PRECHECK / POSTCHECK by the
--   initial-load and CDR-readiness flows.
--
-- Two modes (controlled by bind :require_min):
--   * Monitoring (bind NULL/empty): just report current supplemental-logging state.
--   * Gate (:require_min = 'Y'): RAISE (exit 3 = ERR_PRECHECK) if database-level
--     minimal supplemental logging is OFF, because Integrated capture cannot run
--     reliably without it. Optionally also require force logging when :require_force='Y'.
--
-- Caller sets binds in a preamble, e.g.:
--     VARIABLE require_min   VARCHAR2(1)
--     VARIABLE require_force VARCHAR2(1)
--     EXEC :require_min := 'Y'; :require_force := 'N';
--     @sql/supplemental_log_check.sql
--
-- Safe / identical on 19c and 23ai. Changes NOTHING.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT 3

PROMPT === Database supplemental logging + force logging ===
SELECT supplemental_log_data_min  AS min_sl,
       supplemental_log_data_pk   AS pk_sl,
       supplemental_log_data_ui   AS ui_sl,
       supplemental_log_data_all  AS all_sl,
       force_logging,
       log_mode
FROM   v$database;

DECLARE
  v_require_min   VARCHAR2(1) := UPPER(NVL(TRIM(:require_min),  'N'));
  v_require_force VARCHAR2(1) := UPPER(NVL(TRIM(:require_force),'N'));
  v_min           VARCHAR2(32);
  v_force         VARCHAR2(32);
BEGIN
  SELECT supplemental_log_data_min, force_logging
    INTO v_min, v_force
    FROM v$database;

  IF v_require_min = 'Y' AND v_min NOT IN ('YES','IMPLICIT') THEN
    RAISE_APPLICATION_ERROR(-20051,
      'Minimal supplemental logging is '''||v_min||'''. Integrated capture / CDR '||
      'require at least: ALTER DATABASE ADD SUPPLEMENTAL LOG DATA; precheck failed.');
  END IF;

  IF v_require_force = 'Y' AND v_force <> 'YES' THEN
    RAISE_APPLICATION_ERROR(-20052,
      'FORCE LOGGING is '''||v_force||''' but was required for this replication '||
      'topology (prevents NOLOGGING gaps in the trail); precheck failed.');
  END IF;
END;
/

PROMPT === Per-table supplemental log groups (application schemas) ===
COLUMN owner       FORMAT A20
COLUMN table_name  FORMAT A30
COLUMN log_group   FORMAT A30
COLUMN type        FORMAT A14
COLUMN always      FORMAT A8
SELECT owner, table_name, log_group_name AS log_group, log_group_type AS type, always
FROM   dba_log_groups
WHERE  owner NOT IN ('SYS','SYSTEM','GGADMIN','AUDSYS','DBSNMP','APPQOSSYS')
ORDER  BY owner, table_name
FETCH FIRST 100 ROWS ONLY;

PROMPT === end of supplemental-logging check ===
