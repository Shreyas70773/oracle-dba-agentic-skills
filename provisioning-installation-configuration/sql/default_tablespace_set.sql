-- TIER: T2 | REVERSIBLE | set database DEFAULT permanent + DEFAULT TEMP tablespace (idempotent)
-- Run via: connect_db provisioning default-ts-set "@sql/default_tablespace_set.sql"
-- mechanism: sqlcl-mcp
--
-- Caller DEFINEs (set the one(s) you want to change; leave the other empty to skip):
--   DEFINE DEF_PERM = <tablespace_name>   (becomes DATABASE DEFAULT TABLESPACE; empty = leave as-is)
--   DEFINE DEF_TEMP = <temp_tablespace>   (becomes DATABASE DEFAULT TEMPORARY TABLESPACE; empty = leave as-is)
--
-- Behaviour (per scope):
--   * Verifies the target tablespace EXISTS and is the right type (PERMANENT for DEF_PERM,
--     TEMPORARY for DEF_TEMP). Aborts with a clear error if not -> precheck-style guard.
--   * If the database default already equals the target -> NOOP for that scope.
--   * Otherwise ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE <name>.
--   * Reversible: re-run with the OLD default (printed below as the rollback value).
--
-- NOTE on blast radius: this changes the DEFAULT only. Existing users keep their
--   explicitly-assigned tablespaces; only users created WITHOUT an explicit
--   DEFAULT/TEMPORARY clause afterwards (and users whose default was the DB default)
--   are affected. It does NOT move existing data. Low blast radius -> T2.
--
-- 19c vs 23ai: ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE syntax identical.
--   database_properties / dba_tablespaces present in both. In multitenant, this
--   sets the default for the CURRENT container (root or the connected PDB). The
--   wrapper notes container scope; dba_ai_conn should be connected to the intended PDB.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN property_name  FORMAT A35
COLUMN property_value FORMAT A35

PROMPT === CURRENT defaults (capture as ROLLBACK values) ===
SELECT property_name, property_value
FROM   database_properties
WHERE  property_name IN ('DEFAULT_PERMANENT_TABLESPACE','DEFAULT_TEMP_TABLESPACE')
ORDER  BY property_name;

DECLARE
  v_perm  VARCHAR2(128) := UPPER('&DEF_PERM');
  v_temp  VARCHAR2(128) := UPPER('&DEF_TEMP');
  v_cnt   INTEGER;
  v_cur   VARCHAR2(128);
  v_type  VARCHAR2(20);

  PROCEDURE assert_ident(p IN VARCHAR2) IS
  BEGIN
    IF p IS NOT NULL AND p <> '' AND NOT REGEXP_LIKE(p, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
      RAISE_APPLICATION_ERROR(-20040, 'Invalid tablespace name "'||p||'".');
    END IF;
  END;
BEGIN
  assert_ident(v_perm);
  assert_ident(v_temp);

  -- ---- DEFAULT PERMANENT ----
  IF v_perm IS NOT NULL AND v_perm <> '' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces WHERE tablespace_name = v_perm;
    IF v_cnt = 0 THEN
      RAISE_APPLICATION_ERROR(-20041, 'Permanent tablespace '||v_perm||' does not exist.');
    END IF;
    SELECT contents INTO v_type FROM dba_tablespaces WHERE tablespace_name = v_perm;
    IF v_type <> 'PERMANENT' THEN
      RAISE_APPLICATION_ERROR(-20042, v_perm||' is '||v_type||', not PERMANENT.');
    END IF;

    SELECT property_value INTO v_cur FROM database_properties
     WHERE property_name = 'DEFAULT_PERMANENT_TABLESPACE';
    IF v_cur = v_perm THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: default permanent tablespace already '||v_perm||'.');
    ELSE
      EXECUTE IMMEDIATE 'ALTER DATABASE DEFAULT TABLESPACE '||v_perm;
      DBMS_OUTPUT.PUT_LINE('OK: default permanent tablespace '||v_cur||' -> '||v_perm||'.');
    END IF;
  END IF;

  -- ---- DEFAULT TEMPORARY ----
  IF v_temp IS NOT NULL AND v_temp <> '' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces WHERE tablespace_name = v_temp;
    IF v_cnt = 0 THEN
      RAISE_APPLICATION_ERROR(-20043, 'Temporary tablespace '||v_temp||' does not exist.');
    END IF;
    SELECT contents INTO v_type FROM dba_tablespaces WHERE tablespace_name = v_temp;
    IF v_type <> 'TEMPORARY' THEN
      RAISE_APPLICATION_ERROR(-20044, v_temp||' is '||v_type||', not TEMPORARY.');
    END IF;

    SELECT property_value INTO v_cur FROM database_properties
     WHERE property_name = 'DEFAULT_TEMP_TABLESPACE';
    IF v_cur = v_temp THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: default temporary tablespace already '||v_temp||'.');
    ELSE
      EXECUTE IMMEDIATE 'ALTER DATABASE DEFAULT TEMPORARY TABLESPACE '||v_temp;
      DBMS_OUTPUT.PUT_LINE('OK: default temporary tablespace '||v_cur||' -> '||v_temp||'.');
    END IF;
  END IF;

  IF (v_perm IS NULL OR v_perm = '') AND (v_temp IS NULL OR v_temp = '') THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: neither DEF_PERM nor DEF_TEMP supplied; nothing to do.');
  END IF;
END;
/

PROMPT === NEW defaults after change ===
SELECT property_name, property_value
FROM   database_properties
WHERE  property_name IN ('DEFAULT_PERMANENT_TABLESPACE','DEFAULT_TEMP_TABLESPACE')
ORDER  BY property_name;
