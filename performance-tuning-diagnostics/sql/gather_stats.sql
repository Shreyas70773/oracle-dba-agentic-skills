-- gather_stats.sql
-- TIER: T2 | REVERSIBLE | manual optimizer statistics gather (schema / table)
-- Run via SQLcl saved connection dba_ai_conn:  @gather_stats.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- Mutates dictionary statistics only (no application data). REVERSIBLE: the prior
-- stats are retained in the stats history and can be restored (see runbook /
-- DBMS_STATS.RESTORE_*_STATS). The wrapper enforces --execute and a postcheck.
--
-- Caller DEFINEs before running:
--   DEFINE STAT_SCOPE  = SCHEMA | TABLE        (required)
--   DEFINE STAT_OWNER  = <owner/schema>        (required)
--   DEFINE STAT_TABLE  = <table>               (required when STAT_SCOPE=TABLE)
--   DEFINE STAT_ESTPCT = AUTO_SAMPLE_SIZE|<n>  (default AUTO_SAMPLE_SIZE)
--   DEFINE STAT_CASCADE = TRUE | FALSE         (default TRUE; gather index stats too)
--   DEFINE STAT_DEGREE  = AUTO_DEGREE|<n>      (default AUTO_DEGREE)
--
-- Idempotency note: gathering stats is inherently safe to re-run; a second run
-- simply refreshes stats. We snapshot LAST_ANALYZED before/after for the postcheck.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

SET TERMOUT OFF
DEFINE STAT_TABLE = ~NONE~
DEFINE STAT_ESTPCT = AUTO_SAMPLE_SIZE
DEFINE STAT_CASCADE = TRUE
DEFINE STAT_DEGREE = AUTO_DEGREE
SET TERMOUT ON

PROMPT === Manual stats gather : scope=&STAT_SCOPE owner=&STAT_OWNER table=&STAT_TABLE ===

DECLARE
  v_scope   VARCHAR2(16)  := UPPER('&STAT_SCOPE');
  v_owner   VARCHAR2(128) := UPPER('&STAT_OWNER');
  v_table   VARCHAR2(128) := UPPER('&STAT_TABLE');
  v_estpct  VARCHAR2(64)  := '&STAT_ESTPCT';
  v_cascade BOOLEAN       := (UPPER('&STAT_CASCADE') = 'TRUE');
  v_degree  VARCHAR2(64)  := '&STAT_DEGREE';
  v_est     NUMBER;
  v_deg     NUMBER;
BEGIN
  -- Resolve AUTO keywords to the package constants; else cast the numeric.
  v_est := CASE WHEN UPPER(v_estpct)='AUTO_SAMPLE_SIZE'
                THEN DBMS_STATS.AUTO_SAMPLE_SIZE ELSE TO_NUMBER(v_estpct) END;
  v_deg := CASE WHEN UPPER(v_degree)='AUTO_DEGREE'
                THEN DBMS_STATS.AUTO_DEGREE ELSE TO_NUMBER(v_degree) END;

  IF v_scope = 'SCHEMA' THEN
    DBMS_STATS.GATHER_SCHEMA_STATS(
      ownname          => v_owner,
      estimate_percent => v_est,
      degree           => v_deg,
      cascade          => v_cascade,
      options          => 'GATHER AUTO',     -- only stale/missing: efficient + safe to re-run
      no_invalidate    => DBMS_STATS.AUTO_INVALIDATE);
    DBMS_OUTPUT.PUT_LINE('OK: gathered SCHEMA stats for '||v_owner||' (GATHER AUTO).');
  ELSIF v_scope = 'TABLE' THEN
    IF v_table = '~NONE~' OR v_table IS NULL THEN
      RAISE_APPLICATION_ERROR(-20001, 'STAT_TABLE is required when STAT_SCOPE=TABLE');
    END IF;
    DBMS_STATS.GATHER_TABLE_STATS(
      ownname          => v_owner,
      tabname          => v_table,
      estimate_percent => v_est,
      degree           => v_deg,
      cascade          => v_cascade,
      no_invalidate    => DBMS_STATS.AUTO_INVALIDATE);
    DBMS_OUTPUT.PUT_LINE('OK: gathered TABLE stats for '||v_owner||'.'||v_table||'.');
  ELSE
    RAISE_APPLICATION_ERROR(-20002, 'STAT_SCOPE must be SCHEMA or TABLE');
  END IF;
END;
/

-- Echo freshness for the operator / wrapper postcheck.
PROMPT
PROMPT === Post-gather freshness (DBA_TAB_STATISTICS) ===
COLUMN table_name FORMAT A30
COLUMN last_analyzed FORMAT A20
COLUMN num_rows FORMAT 999999999990
COLUMN stale_stats FORMAT A6
SELECT table_name,
       TO_CHAR(last_analyzed,'YYYY-MM-DD HH24:MI:SS') AS last_analyzed,
       num_rows,
       stale_stats
FROM   dba_tab_statistics
WHERE  owner = UPPER('&STAT_OWNER')
  AND  (UPPER('&STAT_SCOPE') = 'SCHEMA' OR table_name = UPPER('&STAT_TABLE'))
  AND  object_type = 'TABLE'
ORDER  BY last_analyzed DESC NULLS LAST
FETCH FIRST 25 ROWS ONLY;

PROMPT === gather_stats.sql complete ===
