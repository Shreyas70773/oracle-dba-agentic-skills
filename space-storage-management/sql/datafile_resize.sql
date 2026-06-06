-- datafile_resize.sql
-- TIER: T2 | REVERSIBLE | resize-UP / manage AUTOEXTEND on a specific datafile or tempfile (idempotent)
-- Run via: connect_db storage datafile-resize "@sql/datafile_resize.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE DF_KIND  = DATA | TEMP            (DATA -> DBA_DATA_FILES, TEMP -> DBA_TEMP_FILES)
--   DEFINE DF_ID    = <file_id>              (numeric; the file to operate on)
--   DEFINE DF_OP    = RESIZE | AUTOEXTEND | INFO
--   DEFINE DF_SIZE  = <target absolute size, e.g. 20G>   (RESIZE only)
--   DEFINE AE_MODE  = ON | OFF               (AUTOEXTEND only; default ON)
--   DEFINE AE_NEXT  = <next increment, e.g. 512M>        (AUTOEXTEND ON only)
--   DEFINE AE_MAX   = <maxsize, e.g. 60G or UNLIMITED>   (AUTOEXTEND ON only)
--
-- GUARDS / SAFETY:
--   * RESIZE is GROW-ONLY: a target <= current size is a NOOP. Shrinking a datafile
--     (reclaiming space below the high-water mark) is destructive/structural and is a
--     T3 runbook action -> runbooks.md#datafile-segment-shrink.
--   * INFO is read-only (used by the wrapper's dry-run preview and postcheck).
--   * AUTOEXTEND ON to identical NEXT/MAXSIZE = NOOP; AUTOEXTEND OFF when already off = NOOP.
-- Idempotent. Identical syntax on 19c and 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_kind     VARCHAR2(8)   := UPPER('&DF_KIND');
  v_id       INTEGER       := TO_NUMBER('&DF_ID');
  v_op       VARCHAR2(16)  := UPPER('&DF_OP');
  v_ae_mode  VARCHAR2(8)   := UPPER('&AE_MODE');
  v_file     VARCHAR2(513);
  v_cur      NUMBER;
  v_max      NUMBER;
  v_ae       VARCHAR2(8);
  v_tgt      NUMBER;
  v_ddl      VARCHAR2(2000);
  v_obj      VARCHAR2(16);          -- DATAFILE | TEMPFILE keyword for ALTER DATABASE

  FUNCTION to_bytes(p IN VARCHAR2) RETURN NUMBER IS
    s VARCHAR2(64) := UPPER(TRIM(p));
    n NUMBER; u VARCHAR2(2);
  BEGIN
    IF s = 'UNLIMITED' THEN RETURN NULL; END IF;
    u := REGEXP_SUBSTR(s,'[KMGT]$');
    n := TO_NUMBER(REGEXP_SUBSTR(s,'^[0-9]+'));
    RETURN n * CASE u WHEN 'K' THEN 1024 WHEN 'M' THEN 1048576
                      WHEN 'G' THEN 1073741824 WHEN 'T' THEN 1099511627776 ELSE 1 END;
  END;
BEGIN
  IF v_kind = 'TEMP' THEN
    v_obj := 'TEMPFILE';
    SELECT file_name, bytes, NVL(maxbytes,0), autoextensible
      INTO v_file, v_cur, v_max, v_ae
      FROM dba_temp_files WHERE file_id = v_id;
  ELSE
    v_obj := 'DATAFILE';
    SELECT file_name, bytes, NVL(maxbytes,0), autoextensible
      INTO v_file, v_cur, v_max, v_ae
      FROM dba_data_files WHERE file_id = v_id;
  END IF;

  IF v_op = 'INFO' THEN
    DBMS_OUTPUT.PUT_LINE('INFO: '||v_obj||' id='||v_id||' file='||v_file||
      ' size_gb='||ROUND(v_cur/1073741824,2)||
      ' max_gb='||ROUND(v_max/1073741824,2)||' autoextend='||v_ae);
    RETURN;
  END IF;

  IF v_op = 'RESIZE' THEN
    v_tgt := to_bytes('&DF_SIZE');
    IF v_tgt IS NULL THEN
      RAISE_APPLICATION_ERROR(-20020,'RESIZE requires an absolute size (e.g. 20G)');
    END IF;
    IF v_tgt <= v_cur THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: current size '||ROUND(v_cur/1073741824,2)||
        'G >= requested '||'&DF_SIZE'||'. Shrinking is T3 (runbooks.md#datafile-segment-shrink).');
      RETURN;
    END IF;
    v_ddl := 'ALTER DATABASE '||v_obj||' '''||v_file||''' RESIZE &DF_SIZE';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: '||v_obj||' '||v_id||' grown to &DF_SIZE.');

  ELSIF v_op = 'AUTOEXTEND' THEN
    IF v_ae_mode = 'OFF' THEN
      IF v_ae = 'NO' THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: autoextend already OFF on '||v_obj||' '||v_id||'.');
        RETURN;
      END IF;
      v_ddl := 'ALTER DATABASE '||v_obj||' '''||v_file||''' AUTOEXTEND OFF';
    ELSE
      v_ddl := 'ALTER DATABASE '||v_obj||' '''||v_file||
               ''' AUTOEXTEND ON NEXT &AE_NEXT MAXSIZE &AE_MAX';
    END IF;
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: autoextend '||v_ae_mode||' applied to '||v_obj||' '||v_id||'.');

  ELSE
    RAISE_APPLICATION_ERROR(-20021,'DF_OP must be RESIZE | AUTOEXTEND | INFO');
  END IF;
END;
/

-- Echo final state for operator / postcheck (works for both DATA and TEMP).
COLUMN file_name FORMAT A60
COLUMN autoext   FORMAT A4
COLUMN size_gb   FORMAT 999990.99
COLUMN max_gb    FORMAT 999990.99
SELECT 'DATA' AS kind, file_id, SUBSTR(file_name,1,60) AS file_name, autoextensible AS autoext,
       ROUND(bytes/1073741824,2) AS size_gb, ROUND(maxbytes/1073741824,2) AS max_gb
FROM   dba_data_files WHERE file_id = TO_NUMBER('&DF_ID') AND UPPER('&DF_KIND') = 'DATA'
UNION ALL
SELECT 'TEMP' AS kind, file_id, SUBSTR(file_name,1,60) AS file_name, autoextensible AS autoext,
       ROUND(bytes/1073741824,2) AS size_gb, ROUND(maxbytes/1073741824,2) AS max_gb
FROM   dba_temp_files WHERE file_id = TO_NUMBER('&DF_ID') AND UPPER('&DF_KIND') = 'TEMP';
