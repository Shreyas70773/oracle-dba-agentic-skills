-- temp_manage.sql
-- TIER: T2 | REVERSIBLE | temporary tablespace management: add tempfile / autoextend / shrink-space / set default (idempotent)
-- Run via: connect_db storage temp-manage "@sql/temp_manage.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE TT_NAME  = <temporary_tablespace_name>     (must exist & be TEMPORARY)
--   DEFINE TT_OP    = ADDFILE | AUTOEXTEND | SHRINK | SETDEFAULT | INFO
--   DEFINE TF_SPEC  = <tempfile clause WITHOUT leading TEMPFILE keyword>   (ADDFILE only)
--                     e.g. '+TEMP' SIZE 4G AUTOEXTEND ON NEXT 256M MAXSIZE 32G
--   DEFINE TF_TAG   = <unique tag substring to detect "already added">     (ADDFILE only)
--   DEFINE TF_ID    = <tempfile file_id>              (AUTOEXTEND only)
--   DEFINE AE_NEXT  = <next increment>                (AUTOEXTEND only)
--   DEFINE AE_MAX   = <maxsize or UNLIMITED>          (AUTOEXTEND only)
--   DEFINE SHRINK_KEEP = <retain size, e.g. 1G>       (SHRINK only; floor to keep)
--
-- Operations:
--   ADDFILE      ALTER TABLESPACE tt ADD TEMPFILE ...  (grows temp; idempotent via TF_TAG)
--   AUTOEXTEND   ALTER DATABASE TEMPFILE ... AUTOEXTEND ON NEXT.. MAXSIZE..
--   SHRINK       ALTER TABLESPACE tt SHRINK SPACE KEEP <n>  (reclaims free temp space online;
--                fully reversible — temp re-extends on demand. 11gR2+; valid on 19c & 23ai.)
--   SETDEFAULT   ALTER DATABASE DEFAULT TEMPORARY TABLESPACE tt  (idempotent: NOOP if already default)
--   INFO         read-only (dry-run preview / postcheck)
--
-- SAFETY: this script never DROPs a tempfile/tablespace (that is structural -> T3
-- runbooks.md#drop-tempfile). SHRINK SPACE only releases UNUSED temp extents and is
-- reversible. Idempotent throughout. Stable across 19c & 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_name   VARCHAR2(128) := UPPER('&TT_NAME');
  v_op     VARCHAR2(16)  := UPPER('&TT_OP');
  v_cnt    INTEGER;
  v_exist  INTEGER;
  v_curdef VARCHAR2(128);
  v_file   VARCHAR2(513);
  v_ddl    VARCHAR2(4000);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces
   WHERE tablespace_name = v_name AND contents = 'TEMPORARY';
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: temporary tablespace '||v_name||' does not exist.');
    RAISE_APPLICATION_ERROR(-20030,'temporary tablespace not found: '||v_name);
  END IF;

  IF v_op = 'INFO' THEN
    DBMS_OUTPUT.PUT_LINE('INFO: temp tablespace '||v_name||' present; see report below.');
    RETURN;

  ELSIF v_op = 'ADDFILE' THEN
    IF '&TF_TAG' IS NOT NULL AND '&TF_TAG' <> '' THEN
      SELECT COUNT(*) INTO v_exist FROM dba_temp_files
       WHERE tablespace_name = v_name AND INSTR(UPPER(file_name), UPPER('&TF_TAG')) > 0;
      IF v_exist > 0 THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: tempfile matching tag "&TF_TAG" already in '||v_name||'.');
        RETURN;
      END IF;
    END IF;
    v_ddl := 'ALTER TABLESPACE "'||v_name||'" ADD TEMPFILE &TF_SPEC';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: tempfile added to '||v_name||'.');

  ELSIF v_op = 'AUTOEXTEND' THEN
    SELECT file_name INTO v_file FROM dba_temp_files WHERE file_id = TO_NUMBER('&TF_ID');
    v_ddl := 'ALTER DATABASE TEMPFILE '''||v_file||''' AUTOEXTEND ON NEXT &AE_NEXT MAXSIZE &AE_MAX';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: autoextend set on tempfile &TF_ID.');

  ELSIF v_op = 'SHRINK' THEN
    v_ddl := 'ALTER TABLESPACE "'||v_name||'" SHRINK SPACE KEEP &SHRINK_KEEP';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: temp tablespace '||v_name||' shrunk (KEEP &SHRINK_KEEP).');

  ELSIF v_op = 'SETDEFAULT' THEN
    SELECT property_value INTO v_curdef FROM database_properties
     WHERE property_name = 'DEFAULT_TEMP_TABLESPACE';
    IF v_curdef = v_name THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_name||' is already the database default temporary tablespace.');
      RETURN;
    END IF;
    v_ddl := 'ALTER DATABASE DEFAULT TEMPORARY TABLESPACE "'||v_name||'"';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: default temporary tablespace set to '||v_name||' (was '||v_curdef||').');

  ELSE
    RAISE_APPLICATION_ERROR(-20031,'TT_OP must be ADDFILE | AUTOEXTEND | SHRINK | SETDEFAULT | INFO');
  END IF;
END;
/

-- Echo final state for operator / postcheck.
COLUMN tablespace_name FORMAT A24
COLUMN file_name       FORMAT A56
COLUMN autoext         FORMAT A4
COLUMN size_gb         FORMAT 999990.99
COLUMN max_gb          FORMAT 999990.99
SELECT tablespace_name, file_id, SUBSTR(file_name,1,56) AS file_name,
       autoextensible AS autoext,
       ROUND(bytes/1073741824,2) AS size_gb, ROUND(maxbytes/1073741824,2) AS max_gb
FROM   dba_temp_files
WHERE  tablespace_name = UPPER('&TT_NAME')
ORDER  BY file_id;

SET HEADING OFF
SELECT 'KEYVAL default_temp_ts=' || property_value
FROM   database_properties WHERE property_name = 'DEFAULT_TEMP_TABLESPACE';
SELECT 'KEYVAL tempfiles_in_ts=' || TO_CHAR(COUNT(*))
FROM   dba_temp_files WHERE tablespace_name = UPPER('&TT_NAME');
SET HEADING ON
