-- add_datafile.sql
-- TIER: T2 | REVERSIBLE | add a datafile to an existing (smallfile) permanent tablespace (idempotent)
-- Run via: connect_db storage add-datafile "@sql/add_datafile.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs before running (the wrapper script builds these from validated args):
--   DEFINE TS_NAME = <tablespace_name>     (validated identifier; must already exist)
--   DEFINE DF_SPEC = <datafile clause WITHOUT the leading DATAFILE keyword>
--                    e.g.  '+DATA' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G
--                    e.g.  '/u02/oradata/CDB/app02.dbf' SIZE 10G AUTOEXTEND ON NEXT 512M MAXSIZE UNLIMITED
--   DEFINE DF_TAG  = <unique tag substring to detect "already added">  (the wrapper passes the
--                    intended file path / ASM alias so a re-run is a clean NOOP)
--
-- Behaviour:
--   * If a datafile whose FILE_NAME contains DF_TAG already belongs to TS_NAME -> NOOP, exit 0.
--   * If TS_NAME is BIGFILE -> ERROR (bigfile tablespaces have exactly one file; use bigfile_manage.sql).
--   * Otherwise ALTER TABLESPACE ... ADD DATAFILE <DF_SPEC>.
--
-- REVERSIBILITY: a freshly added datafile that contains NO used extents can be
-- dropped to reverse (ALTER TABLESPACE ... DROP DATAFILE) — that DROP is T3
-- (runbooks.md#drop-datafile). Adding a file is low blast-radius; the wrapper still
-- enforces --dry-run default + --execute. Storage paths / ASM disk groups are not secrets.
-- Identical syntax on 19c and 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_name   VARCHAR2(128) := UPPER('&TS_NAME');
  v_tag    VARCHAR2(513) := '&DF_TAG';
  v_cnt    INTEGER;
  v_exist  INTEGER;
  v_big    VARCHAR2(8);
  v_ddl    VARCHAR2(4000);
BEGIN
  -- tablespace must exist
  SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces
   WHERE tablespace_name = v_name AND contents = 'PERMANENT';
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: permanent tablespace '||v_name||' does not exist.');
    RAISE_APPLICATION_ERROR(-20010,'tablespace not found / not permanent: '||v_name);
  END IF;

  -- reject bigfile (one-file) tablespaces
  SELECT bigfile INTO v_big FROM dba_tablespaces WHERE tablespace_name = v_name;
  IF v_big = 'YES' THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: '||v_name||' is BIGFILE; use bigfile_manage.sql RESIZE/AUTOEXTEND instead.');
    RAISE_APPLICATION_ERROR(-20011,'cannot add a datafile to a bigfile tablespace');
  END IF;

  -- idempotency: has the intended file (by tag substring) already been added?
  IF v_tag IS NOT NULL AND v_tag <> '' THEN
    SELECT COUNT(*) INTO v_exist FROM dba_data_files
     WHERE tablespace_name = v_name
       AND INSTR(UPPER(file_name), UPPER(v_tag)) > 0;
    IF v_exist > 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: a datafile matching tag "'||v_tag||'" already exists in '||v_name||'.');
      RETURN;
    END IF;
  END IF;

  v_ddl := 'ALTER TABLESPACE "'||v_name||'" ADD DATAFILE &DF_SPEC';
  DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
  EXECUTE IMMEDIATE v_ddl;
  DBMS_OUTPUT.PUT_LINE('OK: datafile added to '||v_name||'.');
END;
/

-- Echo final state for operator / postcheck.
COLUMN file_name FORMAT A62
COLUMN autoext   FORMAT A4
COLUMN size_gb   FORMAT 999990.99
COLUMN max_gb    FORMAT 999990.99
SELECT file_id                          AS file_id,
       SUBSTR(file_name,1,62)           AS file_name,
       autoextensible                   AS autoext,
       ROUND(bytes/1073741824,2)        AS size_gb,
       ROUND(maxbytes/1073741824,2)     AS max_gb
FROM   dba_data_files
WHERE  tablespace_name = UPPER('&TS_NAME')
ORDER  BY file_id;

-- KEYVAL for the wrapper postcheck (file count must be >= 1).
SET HEADING OFF
SELECT 'KEYVAL datafiles_in_ts=' || TO_CHAR(COUNT(*))
FROM   dba_data_files WHERE tablespace_name = UPPER('&TS_NAME');
SET HEADING ON
