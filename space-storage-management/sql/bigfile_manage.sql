-- bigfile_manage.sql
-- TIER: T2 | REVERSIBLE | bigfile tablespace management: grow/resize-up + autoextend (idempotent)
-- Run via: connect_db storage bf-manage "@sql/bigfile_manage.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE TS_NAME   = <bigfile_tablespace_name>
--   DEFINE BF_OP     = RESIZE | AUTOEXTEND | INFO
--   DEFINE BF_SIZE   = <target absolute size, e.g. 80G>     (RESIZE only)
--   DEFINE AE_NEXT   = <next increment, e.g. 1G>            (AUTOEXTEND only)
--   DEFINE AE_MAX    = <maxsize, e.g. 200G or UNLIMITED>    (AUTOEXTEND only)
--
-- A BIGFILE tablespace has exactly ONE datafile, so we resize the TABLESPACE itself
-- (ALTER TABLESPACE ... RESIZE / AUTOEXTEND), which Oracle maps to that single file.
--
-- GUARDS / SAFETY:
--   * Refuses if the tablespace is NOT bigfile (smallfile add-datafile is a different op).
--   * RESIZE is GROW-ONLY here: if the requested size is <= current size it is a NOOP
--     (shrinking a datafile is destructive/structural -> runbooks.md#datafile-segment-shrink, T3).
--   * INFO is read-only (used by precheck/dry-run preview).
-- Idempotent: re-running RESIZE to the same/lower size = NOOP; AUTOEXTEND to identical
-- settings = NOOP. Stable across 19c & 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_name      VARCHAR2(128) := UPPER('&TS_NAME');
  v_op        VARCHAR2(16)  := UPPER('&BF_OP');
  v_is_big    VARCHAR2(8);
  v_file      VARCHAR2(513);
  v_cur_bytes NUMBER;
  v_ae        VARCHAR2(8);
  v_tgt_bytes NUMBER;
  v_ddl       VARCHAR2(2000);

  FUNCTION to_bytes(p IN VARCHAR2) RETURN NUMBER IS
    s VARCHAR2(64) := UPPER(TRIM(p));
    n NUMBER; u VARCHAR2(2);
  BEGIN
    IF s = 'UNLIMITED' THEN RETURN NULL; END IF;
    u := REGEXP_SUBSTR(s,'[KMGT]$');
    n := TO_NUMBER(REGEXP_SUBSTR(s,'^[0-9]+'));
    RETURN n * CASE u WHEN 'K' THEN 1024
                      WHEN 'M' THEN 1048576
                      WHEN 'G' THEN 1073741824
                      WHEN 'T' THEN 1099511627776
                      ELSE 1 END;
  END;
BEGIN
  SELECT bigfile INTO v_is_big FROM dba_tablespaces WHERE tablespace_name = v_name;
  IF v_is_big <> 'YES' THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: tablespace '||v_name||' is NOT a bigfile tablespace; '||
                         'use add-datafile for smallfile tablespaces.');
    RAISE_APPLICATION_ERROR(-20001,'not a bigfile tablespace');
  END IF;

  SELECT file_name, bytes, autoextensible
    INTO v_file, v_cur_bytes, v_ae
  FROM   dba_data_files WHERE tablespace_name = v_name;

  IF v_op = 'INFO' THEN
    DBMS_OUTPUT.PUT_LINE('INFO: file='||v_file||
        ' size_gb='||ROUND(v_cur_bytes/1073741824,2)||' autoextend='||v_ae);
    RETURN;
  END IF;

  IF v_op = 'RESIZE' THEN
    v_tgt_bytes := to_bytes('&BF_SIZE');
    IF v_tgt_bytes IS NULL THEN
      RAISE_APPLICATION_ERROR(-20002,'RESIZE requires an absolute size (e.g. 80G)');
    END IF;
    IF v_tgt_bytes <= v_cur_bytes THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: current size '||ROUND(v_cur_bytes/1073741824,2)||
        'G >= requested '||'&BF_SIZE'||'. Shrinking is T3 (runbooks.md#datafile-segment-shrink).');
      RETURN;
    END IF;
    v_ddl := 'ALTER TABLESPACE "'||v_name||'" RESIZE &BF_SIZE';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: bigfile tablespace '||v_name||' grown to &BF_SIZE.');

  ELSIF v_op = 'AUTOEXTEND' THEN
    v_ddl := 'ALTER TABLESPACE "'||v_name||'" AUTOEXTEND ON NEXT &AE_NEXT MAXSIZE &AE_MAX';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: autoextend set on '||v_name||' NEXT &AE_NEXT MAXSIZE &AE_MAX.');

  ELSE
    RAISE_APPLICATION_ERROR(-20003,'BF_OP must be RESIZE | AUTOEXTEND | INFO');
  END IF;
END;
/

-- Echo final state for operator / postcheck.
COLUMN file_name FORMAT A60
COLUMN autoext   FORMAT A4
COLUMN size_gb   FORMAT 999990.99
COLUMN max_gb    FORMAT 999990.99
SELECT SUBSTR(file_name,1,60) AS file_name,
       autoextensible         AS autoext,
       ROUND(bytes/1073741824,2)    AS size_gb,
       ROUND(maxbytes/1073741824,2) AS max_gb
FROM   dba_data_files
WHERE  tablespace_name = UPPER('&TS_NAME');
