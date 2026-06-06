-- standby_redo_add.sql
-- TIER: T2 | REVERSIBLE | add ONE standby redo log (SRL) group (idempotent)
-- Run via: connect_db data-guard srl-add "DEFINE ... @sql/standby_redo_add.sql"
--
-- Caller DEFINEs before running:
--   DEFINE SRL_GROUP  = <new group number>             e.g. 21
--   DEFINE SRL_THREAD = <thread number>                e.g. 1
--   DEFINE SRL_BYTES  = <size in bytes>                e.g. 209715200   (must match online redo)
--   DEFINE SRL_MEMBER = <fully qualified member path>  e.g. +REDO  or  /u02/oradata/STBY/srl21.log
--                       For OMF/ASM pass a disk group like +REDO and Oracle names the file.
--
-- Behaviour (idempotent):
--   * If group SRL_GROUP already exists as a STANDBY log -> NOOP (exit 0).
--   * Else: ALTER DATABASE ADD STANDBY LOGFILE THREAD n GROUP g ('member') SIZE bytes.
--
-- Adding an SRL is REVERSIBLE (a quiescent SRL can later be dropped) and does NOT
-- interrupt apply, which is why this is T2 not T3. The wrapper enforces --execute.
-- Stable across 19c and 23ai. For OMF (member is a '+DG' or a dest), the SIZE is
-- still honoured; for a literal path we emit the explicit member name.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt   INTEGER;
  v_omf   BOOLEAN := (SUBSTR('&SRL_MEMBER',1,1) = '+');
  v_ddl   VARCHAR2(1000);
BEGIN
  -- already present? (idempotent guard on group number)
  SELECT COUNT(*) INTO v_cnt
  FROM   v$standby_log
  WHERE  group# = &SRL_GROUP;

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: standby redo log group &SRL_GROUP already exists.');
    RETURN;
  END IF;

  IF v_omf THEN
    -- ASM/OMF: let Oracle name the file inside the disk group / OMF destination.
    v_ddl := 'ALTER DATABASE ADD STANDBY LOGFILE THREAD &SRL_THREAD GROUP &SRL_GROUP SIZE &SRL_BYTES';
  ELSE
    v_ddl := 'ALTER DATABASE ADD STANDBY LOGFILE THREAD &SRL_THREAD GROUP &SRL_GROUP '
             || '(''&SRL_MEMBER'') SIZE &SRL_BYTES';
  END IF;

  DBMS_OUTPUT.PUT_LINE('EXEC: '||v_ddl);
  EXECUTE IMMEDIATE v_ddl;
  DBMS_OUTPUT.PUT_LINE('OK: added standby redo log group &SRL_GROUP (thread &SRL_THREAD).');
END;
/

-- Echo resulting SRL state for the operator / postcheck.
COLUMN group_no FORMAT 9990 HEADING 'GRP#'
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN bytes_mb FORMAT 99999990 HEADING 'SIZE_MB'
COLUMN status   FORMAT A12
SELECT group#  AS group_no,
       thread# AS thread_no,
       bytes/1024/1024 AS bytes_mb,
       status
FROM   v$standby_log
WHERE  group# = &SRL_GROUP;
