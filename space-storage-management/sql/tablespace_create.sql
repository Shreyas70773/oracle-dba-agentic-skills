-- tablespace_create.sql
-- TIER: T2 | REVERSIBLE | create a (permanent | temporary | undo) tablespace (idempotent)
-- Run via: connect_db storage ts-create "@sql/tablespace_create.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs before running (the wrapper script builds these from validated args):
--   DEFINE TS_NAME    = <tablespace_name>           (validated identifier)
--   DEFINE TS_TYPE    = PERMANENT | TEMPORARY | UNDO (default PERMANENT)
--   DEFINE TS_BIGFILE = YES | NO                     (default NO -> smallfile)
--   DEFINE DF_SPEC    = <datafile / tempfile clause WITHOUT the leading DATAFILE/TEMPFILE keyword>
--                       e.g.  '+DATA' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G
--                       e.g.  '/u02/oradata/CDB/app01.dbf' SIZE 10G AUTOEXTEND ON NEXT 512M MAXSIZE UNLIMITED
--   DEFINE EXTRA      = <trailing clause or empty>   e.g. SEGMENT SPACE MANAGEMENT AUTO  (ignored for TEMP/UNDO)
--
-- Behaviour:
--   * If a tablespace with this name already EXISTS -> no-op (prints NOOP, exit 0). IDEMPOTENT.
--   * Otherwise CREATE [BIGFILE] [TEMPORARY|UNDO] TABLESPACE with the supplied storage clause.
--   * Locally managed + (for permanent) ASSM are the modern defaults and are forced unless EXTRA overrides.
--
-- REVERSIBILITY: a freshly created EMPTY tablespace can be dropped to fully reverse
-- (see runbooks.md note). Creating one is low blast-radius; the wrapper still enforces
-- --dry-run default + --execute. No secrets here; storage paths/ASM disk groups are not secrets.
-- Stable across 19c and 23ai EE (bigfile/ASSM/locally-managed syntax identical).

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

-- normalise / default the type & bigfile knobs
COLUMN x NEW_VALUE _unused NOPRINT

DECLARE
  v_cnt      INTEGER;
  v_name     VARCHAR2(128) := UPPER('&TS_NAME');
  v_type     VARCHAR2(16)  := UPPER('&TS_TYPE');
  v_big      VARCHAR2(8)   := UPPER('&TS_BIGFILE');
  v_dfkw     VARCHAR2(16);
  v_big_kw   VARCHAR2(16)  := '';
  v_type_kw  VARCHAR2(16)  := '';
  v_extra    VARCHAR2(400) := '&EXTRA';
  v_ddl      VARCHAR2(4000);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces WHERE tablespace_name = v_name;
  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: tablespace '||v_name||' already exists.');
    RETURN;
  END IF;

  IF v_big = 'YES' THEN v_big_kw := 'BIGFILE '; END IF;

  IF v_type = 'TEMPORARY' THEN
    v_type_kw := 'TEMPORARY ';
    v_dfkw    := 'TEMPFILE';
    v_extra   := '';                      -- ASSM/extent clauses N/A for temp
  ELSIF v_type = 'UNDO' THEN
    v_type_kw := 'UNDO ';
    v_dfkw    := 'DATAFILE';
    v_extra   := '';                      -- undo manages its own segments
  ELSE
    v_type_kw := '';
    v_dfkw    := 'DATAFILE';
    IF v_extra IS NULL OR v_extra = '' THEN
      v_extra := 'EXTENT MANAGEMENT LOCAL AUTOALLOCATE SEGMENT SPACE MANAGEMENT AUTO';
    END IF;
  END IF;

  v_ddl := 'CREATE '||v_big_kw||v_type_kw||'TABLESPACE "'||v_name||'" '||
           v_dfkw||' &DF_SPEC';
  IF v_extra IS NOT NULL AND v_extra <> '' THEN
    v_ddl := v_ddl||' '||v_extra;
  END IF;

  DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
  EXECUTE IMMEDIATE v_ddl;
  DBMS_OUTPUT.PUT_LINE('OK: created tablespace '||v_name||'.');
END;
/

-- Echo final state for operator / postcheck.
COLUMN tablespace_name FORMAT A30
COLUMN bigfile         FORMAT A4
COLUMN contents        FORMAT A10
COLUMN status          FORMAT A10
SELECT tablespace_name, bigfile, contents, status,
       extent_management, segment_space_management
FROM   dba_tablespaces
WHERE  tablespace_name = UPPER('&TS_NAME');
