-- fda_setup.sql
-- TIER: T2 | REVERSIBLE | create/alter a Flashback Data Archive and enable it on a table — idempotent
-- Run via: connect_db flashback fda-setup "DEFINE ... @sql/fda_setup.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem.
--
-- Flashback Data Archive (FDA, "Total Recall") provides long-term, secure row history beyond
-- UNDO retention. Setup is additive and reversible (you can DISABLE archiving on a table or
-- DROP the archive), so it is T2; the wrapper enforces --execute. Enabling archiving on a
-- table does NOT rewrite data — it begins capturing history going forward.
--
-- Caller DEFINEs (wrapper validates identifiers upstream):
--   DEFINE FDA_NAME   = <archive_name>        -- flashback archive to ensure exists
--   DEFINE FDA_TBS    = <tablespace_name>     -- tablespace that stores the history
--   DEFINE FDA_QUOTA  = <n>                   -- quota in MB (0/blank => UNLIMITED-ish via no QUOTA clause)
--   DEFINE FDA_RETAIN = <n>                   -- retention in DAYS (e.g. 365, 2555 for 7y)
--   DEFINE FDA_OWNER  = <schema|NONE>         -- optional table to enable archiving on (NONE = archive only)
--   DEFINE FDA_TABLE  = <table_name|NONE>
--   DEFINE FDA_DEFAULT= yes | no              -- mark this archive as the DB default
--
-- Idempotency:
--   * Archive already present -> ALTER to align retention (no-op if already correct); never re-CREATE.
--   * Table already archive-enabled into this archive -> NOOP on the ALTER TABLE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  v_fda     VARCHAR2(128) := UPPER('&FDA_NAME');
  v_tbs     VARCHAR2(128) := UPPER('&FDA_TBS');
  v_quota   VARCHAR2(40)  := TRIM('&FDA_QUOTA');
  v_retain  PLS_INTEGER   := TO_NUMBER('&FDA_RETAIN');
  v_owner   VARCHAR2(128) := UPPER('&FDA_OWNER');
  v_table   VARCHAR2(128) := UPPER('&FDA_TABLE');
  v_default VARCHAR2(8)   := LOWER('&FDA_DEFAULT');
  v_cnt     INTEGER;
  v_cur_retn PLS_INTEGER;
  v_quota_clause VARCHAR2(60);
  v_default_clause VARCHAR2(20) := '';
BEGIN
  v_quota_clause := CASE WHEN v_quota IS NULL OR v_quota IN ('','0') THEN ''
                         ELSE ' QUOTA '||v_quota||' M' END;
  v_default_clause := CASE WHEN v_default = 'yes' THEN ' DEFAULT' ELSE '' END;

  -- 1) Ensure the flashback archive exists with the requested retention.
  SELECT COUNT(*) INTO v_cnt
  FROM   dba_flashback_archive WHERE flashback_archive_name = v_fda;

  IF v_cnt = 0 THEN
    EXECUTE IMMEDIATE
      'CREATE FLASHBACK ARCHIVE'||v_default_clause||' "'||v_fda||'" '||
      'TABLESPACE "'||v_tbs||'"'||v_quota_clause||
      ' RETENTION '||v_retain||' DAY';
    DBMS_OUTPUT.PUT_LINE('OK: created flashback archive '||v_fda||' (retention '||v_retain||'d).');
  ELSE
    SELECT retention_in_days INTO v_cur_retn
    FROM   dba_flashback_archive WHERE flashback_archive_name = v_fda;
    IF v_cur_retn = v_retain THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: flashback archive '||v_fda||' exists with retention '||v_retain||'d.');
    ELSE
      EXECUTE IMMEDIATE
        'ALTER FLASHBACK ARCHIVE "'||v_fda||'" MODIFY RETENTION '||v_retain||' DAY';
      DBMS_OUTPUT.PUT_LINE('OK: aligned retention of '||v_fda||' from '||v_cur_retn||'d to '||v_retain||'d.');
    END IF;
    -- Make it default if requested and not already.
    IF v_default = 'yes' THEN
      EXECUTE IMMEDIATE 'ALTER FLASHBACK ARCHIVE "'||v_fda||'" SET DEFAULT';
      DBMS_OUTPUT.PUT_LINE('OK: '||v_fda||' set as DEFAULT flashback archive.');
    END IF;
  END IF;

  -- 2) Optionally enable archiving on a table (idempotent).
  IF v_owner NOT IN ('NONE','') AND v_table NOT IN ('NONE','') THEN
    SELECT COUNT(*) INTO v_cnt
    FROM   dba_flashback_archive_tables
    WHERE  owner_name = v_owner AND table_name = v_table
      AND  flashback_archive_name = v_fda;

    IF v_cnt > 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_owner||'.'||v_table||' already archived into '||v_fda||'.');
    ELSE
      EXECUTE IMMEDIATE
        'ALTER TABLE "'||v_owner||'"."'||v_table||'" FLASHBACK ARCHIVE "'||v_fda||'"';
      DBMS_OUTPUT.PUT_LINE('OK: enabled flashback archiving on '||v_owner||'.'||v_table||' into '||v_fda||'.');
    END IF;
  END IF;
END;
/

PROMPT
PROMPT === Resulting state (postcheck source) ===
SET HEADING ON
COLUMN flashback_archive_name FORMAT A30
COLUMN retention_in_days      FORMAT 99999 HEADING 'RETN_DAYS'
COLUMN status                 FORMAT A10
SELECT flashback_archive_name, retention_in_days, status
FROM   dba_flashback_archive
WHERE  flashback_archive_name = UPPER('&FDA_NAME');

PROMPT === fda_setup.sql complete ===
