-- flashback_query.sql
-- TIER: T1 | OBSERVE | read-only Flashback Query (AS OF) + Flashback Version Query (VERSIONS BETWEEN)
-- Run via SQLcl saved connection dba_ai_conn:  @flashback_query.sql
-- Routed through: connect_db flashback fb-query "DEFINE ... @sql/flashback_query.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard). On-prem.
--
-- PURELY READ-ONLY. No DML/DDL. Inspects past states of a table that still exist within
-- UNDO retention (or Flashback Data Archive, if the table is archive-enabled). This is the
-- safe "look before you leap" companion to the mutating flashback operations (table, drop,
-- transaction) and to the T3 FLASHBACK DATABASE runbook.
--
-- Caller DEFINEs before running (the wrapper sets these from CLI flags):
--   DEFINE FB_OWNER   = <schema>             -- table owner (UPPER-cased downstream)
--   DEFINE FB_TABLE   = <table_name>         -- table name
--   DEFINE FB_MODE    = asof | versions      -- which query family to run
--   DEFINE FB_ASOF    = <TS or SCN literal>  -- e.g. TIMESTAMP (SYSTIMESTAMP - INTERVAL '15' MINUTE)
--                                            --      or  SCN 12345678   (include the SCN/TIMESTAMP keyword)
--   DEFINE FB_PRED    = <where predicate>    -- optional row filter, e.g. ID=42 ; default 1=1
--   DEFINE FB_VSTART  = <TS or SCN literal>  -- versions window start (MINVALUE if omitted upstream)
--   DEFINE FB_VEND    = <TS or SCN literal>  -- versions window end   (MAXVALUE if omitted upstream)
--
-- The wrapper validates owner/table as Oracle identifiers and passes the AS OF / VERSIONS
-- expressions verbatim, so the operator controls SCN vs TIMESTAMP. Identifier validation in
-- the wrapper blocks injection via owner/table; predicate/expression are operator-supplied.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Defaults so the script never fails on an undefined substitution variable.
DEFINE FB_OWNER  = "&FB_OWNER"
DEFINE FB_TABLE  = "&FB_TABLE"
DEFINE FB_MODE   = "&FB_MODE"
COLUMN any_undef NOPRINT

PROMPT === Context: current undo retention & flashback capability (read-only) ===
COLUMN name  FORMAT A28
COLUMN value FORMAT A40
SELECT name, value FROM v$parameter WHERE name IN ('undo_retention','db_recovery_file_dest') ORDER BY name;
SELECT 'KEYVAL current_scn=' || TO_CHAR(current_scn) AS info FROM v$database;

PROMPT
PROMPT === Is this table protected by a Flashback Data Archive? (extends history beyond UNDO) ===
COLUMN owner_name      FORMAT A20
COLUMN table_name      FORMAT A30
COLUMN flashback_archive_name FORMAT A30
COLUMN status          FORMAT A10
SELECT owner_name, table_name, flashback_archive_name, status
FROM   dba_flashback_archive_tables
WHERE  owner_name = UPPER('&FB_OWNER')
  AND  table_name = UPPER('&FB_TABLE');

PROMPT
PROMPT === Flashback result ===

SET HEADING ON
BEGIN
  IF UPPER('&FB_MODE') NOT IN ('ASOF','VERSIONS') THEN
    RAISE_APPLICATION_ERROR(-20001,'FB_MODE must be asof|versions (got '||'&FB_MODE'||')');
  END IF;
  -- Guard against a missing AS OF expression in asof mode. In versions mode FB_ASOF is
  -- intentionally empty; the AS OF statement below is skipped entirely via SQL*Plus
  -- conditional compilation so it never reaches the parser with an empty clause.
  IF UPPER('&FB_MODE') = 'ASOF' AND TRIM('&FB_ASOF') IS NULL THEN
    RAISE_APPLICATION_ERROR(-20002,'asof mode requires a non-empty FB_ASOF expression.');
  END IF;
END;
/

-- Pick which branch's statement is COMPILED. The non-active branch is fully commented out
-- with a leading '--' so an empty FB_ASOF (versions mode) — or empty VERSIONS bounds — never
-- reaches the SQL parser as a malformed flashback clause. We use a trailing 'x' sentinel in
-- the CASE result and strip it, so the NEW_VALUE is never an empty string (which would make
-- SQL*Plus/SQLcl prompt interactively). Pre-DEFINE the vars as a belt-and-braces guard.
DEFINE asof_run     = ""
DEFINE asof_skip    = ""
DEFINE versions_run = ""
DEFINE versions_skip = ""
COLUMN asof_run      NEW_VALUE asof_run      NOPRINT
COLUMN asof_skip     NEW_VALUE asof_skip     NOPRINT
COLUMN versions_run  NEW_VALUE versions_run  NOPRINT
COLUMN versions_skip NEW_VALUE versions_skip NOPRINT
SET TERMOUT OFF
-- *_run  = '' (statement runs)   when this branch is active, else '--' (commented out).
-- *_skip = '' (PROMPT runs)       when this branch is INACTIVE, else '--' (suppressed).
SELECT RTRIM(CASE WHEN UPPER('&FB_MODE')='ASOF'     THEN 'x'  ELSE '--x' END,'x') AS asof_run,
       RTRIM(CASE WHEN UPPER('&FB_MODE')='ASOF'     THEN '--x' ELSE 'x'  END,'x') AS asof_skip,
       RTRIM(CASE WHEN UPPER('&FB_MODE')='VERSIONS' THEN 'x'  ELSE '--x' END,'x') AS versions_run,
       RTRIM(CASE WHEN UPPER('&FB_MODE')='VERSIONS' THEN '--x' ELSE 'x'  END,'x') AS versions_skip
FROM   dual;
SET TERMOUT ON

-- ----- AS OF (point-in-time snapshot of current rows) -----
-- FB_ASOF must include the keyword, e.g.:  TIMESTAMP (SYSTIMESTAMP - INTERVAL '15' MINUTE)
--                                     or:  SCN 12345678
-- The leading &asof_skip comments out the whole statement when FB_MODE<>asof.
&asof_run SELECT *
&asof_run FROM   "&FB_OWNER"."&FB_TABLE" AS OF &FB_ASOF
&asof_run WHERE  (&FB_PRED)
&asof_run FETCH FIRST 200 ROWS ONLY;
&asof_skip PROMPT (AS OF branch skipped — FB_MODE is not 'asof')

PROMPT
PROMPT === Flashback Version Query (pseudo-columns: who/when/what changed) ===
COLUMN versions_startscn  HEADING 'START_SCN' FORMAT 9999999999999999
COLUMN versions_endscn    HEADING 'END_SCN'   FORMAT 9999999999999999
COLUMN versions_operation HEADING 'OP'        FORMAT A3
COLUMN versions_xid       HEADING 'XID'       FORMAT A18

-- VERSIONS branch (compiled only when FB_MODE=versions). VERSIONS BETWEEN accepts
-- SCN <a> AND <b>  or  TIMESTAMP <a> AND <b>. The wrapper supplies FB_VSTART/FB_VEND
-- already including MINVALUE/MAXVALUE defaults when the operator omitted a bound.
&versions_run SELECT versions_startscn,
&versions_run        versions_endscn,
&versions_run        versions_operation,
&versions_run        versions_xid,
&versions_run        t.*
&versions_run FROM   "&FB_OWNER"."&FB_TABLE"
&versions_run        VERSIONS BETWEEN &FB_VSTART AND &FB_VEND t
&versions_run WHERE  (&FB_PRED)
&versions_run ORDER  BY versions_startscn
&versions_run FETCH FIRST 200 ROWS ONLY;
&versions_skip PROMPT (VERSIONS branch skipped — FB_MODE is not 'versions')

PROMPT
PROMPT === Hint: to back out a specific bad transaction, capture its XID above and use ===
PROMPT ===       flashback_transaction (DBMS_FLASHBACK.TRANSACTION_BACKOUT).               ===
PROMPT === flashback_query.sql complete ===
