-- TIER: T1 | OBSERVE | read-only preview of a data-masking / subsetting plan
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning mask-preview \
--     "DEFINE RULESET=NONPROD_DEFAULT DEFINE ENV_TAG=TEST @sql/mask_preview.sql"
--
-- Purpose: show exactly what a masking/subsetting run WOULD do, without changing any
-- data. It reads the masking rule table ODB_MASK_RULES (see sql/mask_apply.sql header
-- for its shape) and, for each rule, reports the target table, column, technique, and
-- the number of rows that match the rule's WHERE predicate. This is the dry-run
-- backing query for scripts/data_mask_subset.{sh,ps1}.
--
-- Caller DEFINEs:
--   DEFINE RULESET = NONPROD_DEFAULT   -- named set of rules in ODB_MASK_RULES
--   DEFINE ENV_TAG = TEST              -- environment guard tag; see safety gate below
--
-- SAFETY: masking/subsetting must NEVER run in production. The DB is treated as
-- non-prod ONLY when ALL of these hold (mask_apply.sql ENFORCES them; here we REPORT):
--   (a) DB_UNIQUE_NAME does NOT look like prod (no %PROD%/%PRD%) — UNCONDITIONAL, the
--       caller's ENV_TAG can never neutralize a prod-name match;
--   (b) ENV_TAG is a recognised non-prod tag (TEST/DEV/QA/STAGE/NONPROD); AND
--   (c) the database carries a registered NONPROD marker
--       (DATABASE_PROPERTIES ODB_NONPROD_MARKER='NONPROD').
-- This preview changes nothing; mask_apply.sql additionally requires CONFIRM_APPLY=APPLY
-- to COMMIT (otherwise it runs the rules and rolls back).
--
-- 19c & 23ai: stable (dynamic SQL row counts via DBMS_SQL-free EXECUTE IMMEDIATE).

SET FEEDBACK OFF
SET HEADING ON
SET SERVEROUTPUT ON
SET LINESIZE 220
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN owner       FORMAT A20
COLUMN table_name  FORMAT A30
COLUMN column_name FORMAT A30
COLUMN technique   FORMAT A16
COLUMN action      FORMAT A10
COLUMN match_rows  FORMAT 99999999

PROMPT === Non-prod guard evaluation (ALL must be OK for mask_apply.sql to proceed) ===
COLUMN guard FORMAT A72
-- (a) UNCONDITIONAL prod-name check (ENV_TAG cannot override this).
SELECT CASE
         WHEN UPPER(SYS_CONTEXT('USERENV','DB_UNIQUE_NAME')) LIKE '%PROD%'
           OR UPPER(SYS_CONTEXT('USERENV','DB_UNIQUE_NAME')) LIKE '%PRD%'
         THEN 'BLOCKED (a): DB_UNIQUE_NAME looks like PRODUCTION (refuse to mask)'
         ELSE 'OK (a): DB_UNIQUE_NAME does not look like production'
       END AS guard
FROM dual;
-- (b) ENV_TAG must be a recognised non-prod tag.
SELECT CASE
         WHEN UPPER('&ENV_TAG') IN ('TEST','DEV','QA','STAGE','NONPROD')
         THEN 'OK (b): ENV_TAG=&ENV_TAG is a non-prod tag'
         ELSE 'BLOCKED (b): ENV_TAG=&ENV_TAG is not a non-prod tag'
       END AS guard
FROM dual;
-- (c) Database must carry a registered NONPROD marker (a CLI tag alone is NOT enough).
SELECT CASE
         WHEN (SELECT UPPER(MAX(property_value)) FROM database_properties
                WHERE property_name='ODB_NONPROD_MARKER') = 'NONPROD'
         THEN 'OK (c): registered NONPROD marker present'
         ELSE 'BLOCKED (c): no registered NONPROD marker (see runbooks.md#mask)'
       END AS guard
FROM dual;

PROMPT === Masking / subsetting plan for ruleset &RULESET (PREVIEW; no changes) ===
DECLARE
  v_rows INTEGER;
  v_sql  VARCHAR2(4000);
BEGIN
  FOR r IN (
    SELECT owner, table_name, NVL(column_name,'*') AS column_name,
           technique, action, NVL(where_clause,'1=1') AS where_clause
    FROM   odb_mask_rules
    WHERE  ruleset = UPPER('&RULESET')
    AND    enabled = 'Y'
    ORDER  BY owner, table_name, rule_seq
  ) LOOP
    v_sql := 'SELECT COUNT(*) FROM "'||r.owner||'"."'||r.table_name||'" WHERE '||r.where_clause;
    BEGIN
      EXECUTE IMMEDIATE v_sql INTO v_rows;
    EXCEPTION WHEN OTHERS THEN
      v_rows := -1;  -- predicate or object problem; surfaced as -1 for the operator
    END;
    DBMS_OUTPUT.PUT_LINE(RPAD(r.owner,20)||' '||RPAD(r.table_name,30)||' '||
                         RPAD(r.column_name,30)||' '||RPAD(r.technique,16)||' '||
                         RPAD(r.action,10)||' '||LPAD(TO_CHAR(v_rows),9));
  END LOOP;
END;
/

PROMPT === mask preview complete (NO data changed) ===
