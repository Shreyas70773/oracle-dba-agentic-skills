-- gather_fixed_dict_stats.sql
-- TIER: T2 | REVERSIBLE | gather FIXED-OBJECT and/or DATA-DICTIONARY statistics
-- Run via SQLcl saved connection dba_ai_conn:  @gather_fixed_dict_stats.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- Mutates dictionary/fixed-object stats only (no application data). REVERSIBLE via
-- the stats history (DBMS_STATS.RESTORE_DICTIONARY_STATS). Wrapper enforces --execute.
--
-- Caller DEFINEs before running:
--   DEFINE STAT_KIND = FIXED | DICT | BOTH      (default BOTH)
--
-- Guidance:
--   * FIXED-object stats (GATHER_FIXED_OBJECTS_STATS) describe X$ tables behind the
--     V$ views. Gather when the system has a REPRESENTATIVE workload running (e.g.
--     a few hours after a busy period), NOT on an idle/just-started instance.
--   * DICTIONARY stats (GATHER_DICTIONARY_STATS) cover the SYS/SYSTEM dictionary
--     tables. Gather after large DDL churn or major version/patch changes.
--   These are typically run on a cadence (e.g. monthly / post-patch), not nightly.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

SET TERMOUT OFF
DEFINE STAT_KIND = BOTH
SET TERMOUT ON

PROMPT === Fixed/Dictionary stats gather : kind=&STAT_KIND ===

DECLARE
  v_kind VARCHAR2(16) := UPPER('&STAT_KIND');
BEGIN
  IF v_kind NOT IN ('FIXED','DICT','BOTH') THEN
    RAISE_APPLICATION_ERROR(-20010, 'STAT_KIND must be FIXED, DICT or BOTH');
  END IF;

  IF v_kind IN ('FIXED','BOTH') THEN
    -- Fixed-object (X$) statistics. AUTO_SAMPLE_SIZE/degree internally. Same API 19c/23ai.
    DBMS_STATS.GATHER_FIXED_OBJECTS_STATS(no_invalidate => DBMS_STATS.AUTO_INVALIDATE);
    DBMS_OUTPUT.PUT_LINE('OK: gathered FIXED-object statistics.');
  END IF;

  IF v_kind IN ('DICT','BOTH') THEN
    -- Data-dictionary statistics (SYS/SYSTEM). Same API 19c/23ai.
    DBMS_STATS.GATHER_DICTIONARY_STATS(
      estimate_percent => DBMS_STATS.AUTO_SAMPLE_SIZE,
      degree           => DBMS_STATS.AUTO_DEGREE,
      options          => 'GATHER AUTO',
      no_invalidate    => DBMS_STATS.AUTO_INVALIDATE);
    DBMS_OUTPUT.PUT_LINE('OK: gathered DATA-DICTIONARY statistics (GATHER AUTO).');
  END IF;
END;
/

-- Freshness echo for the postcheck.
PROMPT
PROMPT === Fixed-object stats freshness (DBA_TAB_STATISTICS, object_type=FIXED TABLE) ===
COLUMN last_fixed NEW_VALUE _last_fixed NOPRINT
SELECT TO_CHAR(MAX(last_analyzed),'YYYY-MM-DD HH24:MI:SS') AS last_fixed
FROM   dba_tab_statistics
WHERE  object_type = 'FIXED TABLE';
PROMPT Most recent FIXED-object LAST_ANALYZED: &_last_fixed

PROMPT
PROMPT === Dictionary stats freshness (DBA_TAB_STATISTICS, SYS, sample) ===
COLUMN table_name FORMAT A30
COLUMN last_analyzed FORMAT A20
SELECT table_name,
       TO_CHAR(last_analyzed,'YYYY-MM-DD HH24:MI:SS') AS last_analyzed
FROM   dba_tab_statistics
WHERE  owner = 'SYS'
  AND  object_type = 'TABLE'
ORDER  BY last_analyzed DESC NULLS LAST
FETCH FIRST 10 ROWS ONLY;

PROMPT === gather_fixed_dict_stats.sql complete ===
