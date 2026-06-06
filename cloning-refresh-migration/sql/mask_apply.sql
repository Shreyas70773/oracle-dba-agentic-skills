-- TIER: T2 | REVERSIBLE | apply data masking / subsetting rules to a NON-PROD database
-- Run via SQLcl through the saved named connection dba_ai_conn (only on --execute):
--   connect_db cloning mask-apply \
--     "DEFINE RULESET=NONPROD_DEFAULT DEFINE ENV_TAG=TEST DEFINE CONFIRM_APPLY=APPLY @sql/mask_apply.sql"
-- Omit CONFIRM_APPLY (or set it to anything but APPLY) to run the rules and ROLL BACK.
--
-- Purpose: irreversibly de-identify sensitive columns and subset (delete) rows in a
-- NON-PROD copy, driven by the rule table ODB_MASK_RULES. It is "reversible" at the
-- environment level (the non-prod DB can simply be re-cloned/re-refreshed from
-- source), but the data changes themselves are deliberately one-way (you must not be
-- able to recover the original PII). It is T2 because blast radius is confined to
-- non-prod AND it is gated by a hard production guard + the wrapper's --dry-run
-- default. NEVER run against production.
--
-- Rule table (create once per non-prod DB; safe to keep under version control):
--   CREATE TABLE odb_mask_rules (
--     ruleset      VARCHAR2(30)  NOT NULL,     -- e.g. NONPROD_DEFAULT
--     rule_seq     NUMBER        NOT NULL,
--     owner        VARCHAR2(128) NOT NULL,
--     table_name   VARCHAR2(128) NOT NULL,
--     column_name  VARCHAR2(128),              -- NULL for action=SUBSET (row delete)
--     technique    VARCHAR2(16)  NOT NULL,     -- NULLIFY|FIXED|HASH|SHUFFLE_NA|EMAIL|SUBSET
--     action       VARCHAR2(10)  NOT NULL,     -- MASK | SUBSET
--     where_clause VARCHAR2(2000),             -- predicate (default 1=1)
--     fixed_value  VARCHAR2(200),              -- for technique=FIXED
--     enabled      CHAR(1)       DEFAULT 'Y',
--     CONSTRAINT odb_mask_rules_pk PRIMARY KEY (ruleset, rule_seq)
--   );
--
-- Caller DEFINEs:
--   DEFINE RULESET = NONPROD_DEFAULT
--   DEFINE ENV_TAG = TEST     -- POSITIVE assertion: must be a non-prod tag
--                             -- (TEST/DEV/QA/STAGE/NONPROD). The tag can NEVER
--                             -- neutralize a prod-name match (see guard below).
--
-- Idempotency: masking techniques are written to be re-runnable. NULLIFY/FIXED/EMAIL
-- converge to a fixed masked value, so a second run is a near no-op (it only re-touches
-- rows still matching the predicate). HASH is deterministic. SUBSET deletes rows that
-- match the predicate; once deleted a re-run matches fewer/no rows. The script reports
-- rows affected per rule.
--
-- 19c & 23ai: identical PL/SQL. STANDARD_HASH is available on both EE.
--
-- DEFENCE IN DEPTH (this script is irreversible PII destruction; treat all three as gates):
--   (1) UNCONDITIONAL prod-name refusal: a %PROD%/%PRD% DB_UNIQUE_NAME is refused no
--       matter what ENV_TAG says. The operator's tag can NEVER turn this off.
--   (2) POSITIVE non-prod marker required: in addition to a non-prod ENV_TAG, the
--       database must carry a registered NONPROD marker (DATABASE_PROPERTIES key
--       ODB_NONPROD_MARKER='NONPROD'). A bare CLI tag is NOT sufficient on its own.
--   (3) Explicit confirmation: the caller must pass CONFIRM_APPLY=APPLY to reach COMMIT.
--       The default (preview/any other value) prints the plan + per-rule counts and
--       ROLLS BACK, so a real --execute still cannot destroy PII without CONFIRM_APPLY.
-- Rollback path (irreversible at the data level): re-clone / re-refresh the non-prod
-- environment from source (see references/runbooks.md#mask and the testdev_refresh call site).

SET FEEDBACK ON
SET SERVEROUTPUT ON
SET LINESIZE 220
WHENEVER SQLERROR EXIT 1

-- ---- (1) UNCONDITIONAL HARD PRODUCTION GUARD --------------------------------
-- A prod-looking DB_UNIQUE_NAME is refused outright. This fires INDEPENDENTLY of the
-- caller-supplied ENV_TAG, so ENV_TAG=TEST against SALESPROD can NOT bypass it.
DECLARE
  v_uniq VARCHAR2(128) := UPPER(SYS_CONTEXT('USERENV','DB_UNIQUE_NAME'));
BEGIN
  IF v_uniq LIKE '%PROD%' OR v_uniq LIKE '%PRD%' THEN
    RAISE_APPLICATION_ERROR(-20160,
      'Refusing to mask: DB_UNIQUE_NAME='||v_uniq||' looks like PRODUCTION. '||
      'Masking is non-prod ONLY and this guard cannot be overridden by ENV_TAG.');
  END IF;
END;
/

-- ---- (2) POSITIVE NON-PROD ASSERTIONS (tag AND registered DB marker) --------
-- ENV_TAG must be a recognised non-prod tag, AND the database itself must carry a
-- registered NONPROD marker. Register it ONCE per verified non-prod DB with:
--   EXEC DBMS_PDB.SET_DATABASE_PROPERTY... (or, simplest, a row your provisioning sets):
--   -- BEGIN DBMS_OUTPUT.PUT_LINE('see runbooks.md#mask for the marker DDL'); END;
-- The marker is read from DATABASE_PROPERTIES (property_name='ODB_NONPROD_MARKER').
DECLARE
  v_tag    VARCHAR2(30) := UPPER('&ENV_TAG');
  v_marker VARCHAR2(64);
BEGIN
  IF v_tag NOT IN ('TEST','DEV','QA','STAGE','NONPROD') THEN
    RAISE_APPLICATION_ERROR(-20162,
      'Refusing to mask: ENV_TAG='||v_tag||' is not a recognised non-prod tag '||
      '(TEST/DEV/QA/STAGE/NONPROD).');
  END IF;

  BEGIN
    SELECT UPPER(property_value) INTO v_marker
    FROM   database_properties
    WHERE  property_name = 'ODB_NONPROD_MARKER';
  EXCEPTION WHEN NO_DATA_FOUND THEN
    v_marker := NULL;
  END;

  IF v_marker IS NULL OR v_marker != 'NONPROD' THEN
    RAISE_APPLICATION_ERROR(-20163,
      'Refusing to mask: database carries no registered NONPROD marker '||
      '(DATABASE_PROPERTIES ODB_NONPROD_MARKER=''NONPROD''). A CLI ENV_TAG alone is '||
      'NOT sufficient. Register the marker on a verified non-prod DB first; see '||
      'references/runbooks.md#mask.');
  END IF;
END;
/

PROMPT === Applying ruleset &RULESET (NON-PROD) ===
-- (3) CONFIRM_APPLY gate: only the literal CONFIRM_APPLY=APPLY commits. Any other
-- value (default 'PREVIEW') runs the rules, REPORTS per-rule counts, then ROLLS BACK.
DECLARE
  v_sql     VARCHAR2(8000);
  v_cnt     INTEGER;
  v_total   INTEGER := 0;
  v_set     VARCHAR2(4000);
  v_where   VARCHAR2(2000);
  v_confirm VARCHAR2(30) := UPPER('&CONFIRM_APPLY');
  v_commit  BOOLEAN      := (UPPER('&CONFIRM_APPLY') = 'APPLY');
BEGIN
  IF NOT v_commit THEN
    DBMS_OUTPUT.PUT_LINE('*** CONFIRM_APPLY='||v_confirm||' (not APPLY): rules will run '||
                         'then ROLL BACK. Pass CONFIRM_APPLY=APPLY to COMMIT. ***');
  END IF;
  FOR r IN (
    SELECT owner, table_name, column_name, UPPER(technique) AS technique,
           UPPER(action) AS action, NVL(where_clause,'1=1') AS where_clause,
           fixed_value
    FROM   odb_mask_rules
    WHERE  ruleset = UPPER('&RULESET')
    AND    enabled = 'Y'
    ORDER  BY owner, table_name, rule_seq
  ) LOOP
    v_where := r.where_clause;

    IF r.action = 'SUBSET' THEN
      -- Row subsetting: delete rows matching predicate (e.g. keep only recent data).
      v_sql := 'DELETE FROM "'||r.owner||'"."'||r.table_name||'" WHERE '||v_where;

    ELSE  -- action = MASK : build the SET expression from the technique
      CASE r.technique
        WHEN 'NULLIFY'    THEN v_set := '"'||r.column_name||'" = NULL';
        WHEN 'FIXED'      THEN v_set := '"'||r.column_name||'" = '''||REPLACE(r.fixed_value,'''','''''')||'''';
        WHEN 'HASH'       THEN v_set := '"'||r.column_name||'" = LOWER(STANDARD_HASH("'||r.column_name||'",''SHA256''))';
        WHEN 'EMAIL'      THEN v_set := '"'||r.column_name||'" = ''user''||ROWNUM||''@example.invalid''';
        WHEN 'SHUFFLE_NA' THEN v_set := '"'||r.column_name||'" = SUBSTR(STANDARD_HASH("'||r.column_name||'",''SHA256''),1,12)';
        ELSE RAISE_APPLICATION_ERROR(-20161, 'Unknown masking technique: '||r.technique);
      END CASE;
      v_sql := 'UPDATE "'||r.owner||'"."'||r.table_name||'" SET '||v_set||' WHERE '||v_where;
    END IF;

    EXECUTE IMMEDIATE v_sql;
    v_cnt := SQL%ROWCOUNT;
    v_total := v_total + v_cnt;
    DBMS_OUTPUT.PUT_LINE(r.action||' '||r.owner||'.'||r.table_name||
                         CASE WHEN r.column_name IS NOT NULL THEN '.'||r.column_name ELSE '' END||
                         ' ('||NVL(r.technique,'-')||') rows='||v_cnt);
  END LOOP;
  IF v_commit THEN
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('TOTAL rows affected: '||v_total||' (COMMITTED)');
  ELSE
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('TOTAL rows that WOULD be affected: '||v_total||
                         ' (ROLLED BACK; pass CONFIRM_APPLY=APPLY to commit)');
  END IF;
END;
/

PROMPT === mask apply complete (committed only when CONFIRM_APPLY=APPLY) ===
