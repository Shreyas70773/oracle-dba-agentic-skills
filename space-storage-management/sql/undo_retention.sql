-- undo_retention.sql
-- TIER: T2 | REVERSIBLE | undo sizing/retention: set UNDO_RETENTION, RETENTION GUARANTEE, undo-file autoextend (idempotent)
-- Run via: connect_db storage undo-retention "@sql/undo_retention.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE UN_OP        = SETRETENTION | GUARANTEE | NOGUARANTEE | AUTOEXTEND | INFO
--   DEFINE UN_RETENTION = <seconds, e.g. 3600>            (SETRETENTION only)
--   DEFINE UN_FILE_ID   = <undo datafile file_id>         (AUTOEXTEND only)
--   DEFINE AE_NEXT      = <next increment, e.g. 256M>     (AUTOEXTEND only)
--   DEFINE AE_MAX       = <maxsize, e.g. 32G or UNLIMITED>(AUTOEXTEND only)
--   DEFINE UN_SCOPE     = BOTH | SPFILE | MEMORY          (SETRETENTION; default BOTH)
--
-- Operations (all on the CURRENTLY ACTIVE undo tablespace named by UNDO_TABLESPACE):
--   SETRETENTION  ALTER SYSTEM SET undo_retention=<n> SCOPE=<scope>   (idempotent: NOOP if unchanged)
--   GUARANTEE     ALTER TABLESPACE <undo_ts> RETENTION GUARANTEE      (idempotent)
--   NOGUARANTEE   ALTER TABLESPACE <undo_ts> RETENTION NOGUARANTEE    (idempotent)
--   AUTOEXTEND    ALTER DATABASE DATAFILE <undo file> AUTOEXTEND ON NEXT.. MAXSIZE..
--   INFO          read-only: current retention, tuned retention, ORA-01555 count, file sizes
--
-- NOTE: this script does NOT create or SWITCH the undo tablespace (creating a new
-- larger undo TS and ALTER SYSTEM SET undo_tablespace=... then DROPping the old one
-- is structural/destructive -> T3 runbooks.md#undo-tablespace-switch). Here we only
-- tune retention + grow the existing undo files, which is reversible/low-risk.
-- Idempotent. RETENTION GUARANTEE syntax + undo views identical on 19c and 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_op       VARCHAR2(16) := UPPER('&UN_OP');
  v_scope    VARCHAR2(8)  := UPPER('&UN_SCOPE');
  v_undots   VARCHAR2(128);
  v_cur_ret  NUMBER;
  v_tgt_ret  NUMBER;
  v_guar     VARCHAR2(16);
  v_file     VARCHAR2(513);
  v_ddl      VARCHAR2(2000);
BEGIN
  -- resolve the active undo tablespace
  SELECT UPPER(value) INTO v_undots FROM v$parameter WHERE name = 'undo_tablespace';
  IF v_undots IS NULL THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: no active UNDO_TABLESPACE (manual undo?).');
    RAISE_APPLICATION_ERROR(-20040,'undo_tablespace not set');
  END IF;
  SELECT TO_NUMBER(value) INTO v_cur_ret FROM v$parameter WHERE name = 'undo_retention';

  IF v_op = 'INFO' THEN
    DBMS_OUTPUT.PUT_LINE('INFO: undo_tablespace='||v_undots||' undo_retention='||v_cur_ret||'s');
    RETURN;

  ELSIF v_op = 'SETRETENTION' THEN
    v_tgt_ret := TO_NUMBER('&UN_RETENTION');
    IF v_tgt_ret = v_cur_ret THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: undo_retention already '||v_cur_ret||'s.');
      RETURN;
    END IF;
    IF v_scope NOT IN ('BOTH','SPFILE','MEMORY') THEN v_scope := 'BOTH'; END IF;
    v_ddl := 'ALTER SYSTEM SET undo_retention='||v_tgt_ret||' SCOPE='||v_scope;
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: undo_retention set '||v_cur_ret||' -> '||v_tgt_ret||'s (SCOPE='||v_scope||').');

  ELSIF v_op IN ('GUARANTEE','NOGUARANTEE') THEN
    SELECT retention INTO v_guar FROM dba_tablespaces WHERE tablespace_name = v_undots;
    IF (v_op = 'GUARANTEE'   AND v_guar = 'GUARANTEE')
    OR (v_op = 'NOGUARANTEE' AND v_guar = 'NOGUARANTEE') THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_undots||' retention already '||v_guar||'.');
      RETURN;
    END IF;
    v_ddl := 'ALTER TABLESPACE "'||v_undots||'" RETENTION '||
             CASE v_op WHEN 'GUARANTEE' THEN 'GUARANTEE' ELSE 'NOGUARANTEE' END;
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: '||v_undots||' retention set to '||v_op||'.');

  ELSIF v_op = 'AUTOEXTEND' THEN
    SELECT file_name INTO v_file FROM dba_data_files
     WHERE file_id = TO_NUMBER('&UN_FILE_ID') AND tablespace_name = v_undots;
    v_ddl := 'ALTER DATABASE DATAFILE '''||v_file||''' AUTOEXTEND ON NEXT &AE_NEXT MAXSIZE &AE_MAX';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: autoextend set on undo file &UN_FILE_ID.');

  ELSE
    RAISE_APPLICATION_ERROR(-20041,'UN_OP must be SETRETENTION | GUARANTEE | NOGUARANTEE | AUTOEXTEND | INFO');
  END IF;
END;
/

-- Echo final state for operator / postcheck.
COLUMN name  FORMAT A20
COLUMN value FORMAT A30
SELECT name, value FROM v$parameter
WHERE  name IN ('undo_management','undo_tablespace','undo_retention') ORDER BY name;

PROMPT
COLUMN tablespace_name FORMAT A24
COLUMN retention       FORMAT A12
SELECT tablespace_name, retention
FROM   dba_tablespaces
WHERE  contents = 'UNDO';

PROMPT
PROMPT --- Sizing signals (V$UNDOSTAT, last 24h) ---
COLUMN max_tuned_sec FORMAT 9999990
COLUMN max_qlen_sec  FORMAT 9999990
COLUMN ora01555      FORMAT 999990
SELECT MAX(tuned_undoretention) AS max_tuned_sec,
       MAX(maxquerylen)         AS max_qlen_sec,
       SUM(ssolderrcnt)         AS ora01555
FROM   v$undostat WHERE begin_time > SYSDATE - 1;

SET HEADING OFF
SELECT 'KEYVAL undo_retention_sec=' || value FROM v$parameter WHERE name = 'undo_retention';
SELECT 'KEYVAL undo_max_tuned_sec=' ||
       NVL(TO_CHAR((SELECT MAX(tuned_undoretention) FROM v$undostat WHERE begin_time > SYSDATE - 1)),'NULL')
FROM dual;
SET HEADING ON
