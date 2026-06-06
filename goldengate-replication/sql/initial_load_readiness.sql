-- TIER: T1 | OBSERVE | read-only initial-load readiness + instantiation-SCN capture
-- Run via: connect_db goldengate initial-load-readiness "<preamble> @sql/initial_load_readiness.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn).
--
-- Purpose:
--   Pre-flight for a GoldenGate initial load (instantiation). It (a) reports the
--   current SCN to use as the instantiation point (so Replicat can HANDLECOLLISIONS
--   /apply only changes after the load's consistent point), (b) confirms the source
--   is in a state suitable for a consistent export (ARCHIVELOG, supplemental logging,
--   reasonable undo retention), and (c) reports per-schema object counts so the load
--   plan and the post-load row-count compare have a baseline.
--
-- Modes:
--   * Monitoring (default): report SCN + readiness signals, never fail.
--   * Gate (:require_ready = 'Y'): RAISE (exit 3 = ERR_PRECHECK) when a hard
--     prerequisite for a consistent capture-based instantiation is missing
--     (NOARCHIVELOG, or minimal supplemental logging OFF).
--
-- Optional bind :load_schemas (CSV, upper-case) scopes the object-count baseline.
-- Caller preamble example:
--     VARIABLE require_ready VARCHAR2(1)
--     VARIABLE load_schemas  VARCHAR2(4000)
--     EXEC :require_ready := 'Y'; :load_schemas := 'HR,SALES';
--     @sql/initial_load_readiness.sql
--
-- Safe on 19c and 23ai. Changes NOTHING. Never prompts.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 3

PROMPT === Instantiation SCN (record this; use AT SCN for export / AFTERCSN for Replicat) ===
SET HEADING OFF
SELECT 'KEYVAL instantiation_scn=' || TO_CHAR(current_scn) FROM v$database;
SELECT 'KEYVAL db_name='           || name        FROM v$database;
SELECT 'KEYVAL log_mode='          || log_mode    FROM v$database;
SET HEADING ON

PROMPT
PROMPT === Source readiness signals ===
COLUMN item  FORMAT A40
COLUMN value FORMAT A40
SELECT 'log_mode'                 AS item, log_mode                  AS value FROM v$database
UNION ALL
SELECT 'force_logging',           force_logging                              FROM v$database
UNION ALL
SELECT 'supplemental_log_min',    supplemental_log_data_min                  FROM v$database
UNION ALL
SELECT 'undo_retention(s)',       value FROM v$parameter WHERE name = 'undo_retention'
UNION ALL
SELECT 'enable_goldengate_replication',
       value FROM v$parameter WHERE name = 'enable_goldengate_replication';

PROMPT
PROMPT === Per-schema object baseline for the load (scoped by :load_schemas if set) ===
COLUMN owner       FORMAT A24
COLUMN tables      FORMAT 9999990
COLUMN rows_est    FORMAT 999999999990
WITH scope AS (
  SELECT UPPER(TRIM(:load_schemas)) AS s FROM dual
)
SELECT t.owner,
       COUNT(*)        AS tables,
       SUM(NVL(t.num_rows,0)) AS rows_est
FROM   dba_tables t, scope
WHERE  t.owner NOT IN ('SYS','SYSTEM','OUTLN','DBSNMP','APPQOSSYS','GGADMIN',
                       'AUDSYS','GSMADMIN_INTERNAL','XDB','WMSYS','CTXSYS','MDSYS')
AND   (scope.s IS NULL OR scope.s = ''
        OR ','||scope.s||',' LIKE '%,'||t.owner||',%')
GROUP  BY t.owner
ORDER  BY t.owner;

DECLARE
  v_require VARCHAR2(1) := UPPER(NVL(TRIM(:require_ready),'N'));
  v_logmode VARCHAR2(20);
  v_min     VARCHAR2(20);
BEGIN
  IF v_require <> 'Y' THEN RETURN; END IF;
  SELECT log_mode, supplemental_log_data_min INTO v_logmode, v_min FROM v$database;
  IF v_logmode <> 'ARCHIVELOG' THEN
    RAISE_APPLICATION_ERROR(-20071,
      'Database is '||v_logmode||'; a capture-based / consistent instantiation '||
      'requires ARCHIVELOG mode. Initial-load readiness gate failed.');
  END IF;
  IF v_min NOT IN ('YES','IMPLICIT') THEN
    RAISE_APPLICATION_ERROR(-20072,
      'Minimal supplemental logging is '''||v_min||'''; enable it before capture '||
      'instantiation. Initial-load readiness gate failed.');
  END IF;
END;
/

PROMPT === end of initial-load readiness ===
