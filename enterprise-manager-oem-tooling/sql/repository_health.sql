-- repository_health.sql
-- TIER: T1 | OBSERVE | read-only OEM (Cloud Control) Management Repository health report
-- Run via SQLcl saved connection dba_ai_conn:  @repository_health.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- The OMS Management Repository is an ordinary Oracle DB hosting the SYSMAN schema.
-- This script is 100% read-only: no DML/DDL, no secrets. It degrades gracefully
-- when the connected user cannot see SYSMAN/MGMT_* objects (prints a note, no error).
-- Output is greppable: KEYVAL lines are machine-parseable for alerting.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === OEM repository database identity (V$DATABASE / V$INSTANCE) ===
COLUMN name        FORMAT A16
COLUMN open_mode   FORMAT A18
COLUMN log_mode    FORMAT A14
COLUMN db_role     FORMAT A18
COLUMN host_name   FORMAT A40
SELECT d.name                    AS name,
       d.open_mode               AS open_mode,
       d.log_mode                AS log_mode,
       d.database_role           AS db_role,
       i.host_name               AS host_name,
       i.version                 AS version
FROM   v$database d CROSS JOIN v$instance i;

PROMPT
PROMPT === Is this a SYSMAN / OEM repository? (read-only probe) ===
SET HEADING OFF
DECLARE
  v_sysman   NUMBER := 0;
  v_repo     NUMBER := 0;
BEGIN
  SELECT COUNT(*) INTO v_sysman FROM all_users WHERE username = 'SYSMAN';
  IF v_sysman = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL sysman_present=0');
    DBMS_OUTPUT.PUT_LINE('NOTE: SYSMAN schema not visible from this connection; '
      || 'this DB may not be an OEM repository, or dba_ai_conn lacks visibility. '
      || 'Repository-internal sections below will be skipped.');
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL sysman_present=1');
    BEGIN
      SELECT COUNT(*) INTO v_repo FROM all_objects
      WHERE owner = 'SYSMAN' AND object_name = 'MGMT_TARGETS';
    EXCEPTION WHEN OTHERS THEN v_repo := 0; END;
    DBMS_OUTPUT.PUT_LINE('KEYVAL mgmt_targets_visible=' || v_repo);
  END IF;
END;
/
SET HEADING ON

PROMPT
PROMPT === Repository tablespace headroom (SYSAUX + MGMT_* if any) — DBA_DATA_FILES/FREE_SPACE ===
COLUMN tablespace_name FORMAT A24
COLUMN alloc_gb        FORMAT 999990.99
COLUMN free_gb         FORMAT 999990.99
COLUMN pct_used        FORMAT 9990.99
SELECT df.tablespace_name                                          AS tablespace_name,
       ROUND(df.bytes / 1073741824, 2)                             AS alloc_gb,
       ROUND(NVL(fs.bytes, 0) / 1073741824, 2)                     AS free_gb,
       ROUND((df.bytes - NVL(fs.bytes, 0)) / df.bytes * 100, 2)    AS pct_used
FROM   (SELECT tablespace_name, SUM(bytes) bytes
        FROM   dba_data_files GROUP BY tablespace_name) df
LEFT JOIN (SELECT tablespace_name, SUM(bytes) bytes
        FROM   dba_free_space GROUP BY tablespace_name) fs
  ON   df.tablespace_name = fs.tablespace_name
WHERE  df.tablespace_name = 'SYSAUX'
   OR  df.tablespace_name LIKE 'MGMT%'
ORDER  BY pct_used DESC;

PROMPT
PROMPT === SYSAUX occupants (OEM repo lives here) — V$SYSAUX_OCCUPANTS top consumers ===
COLUMN occupant_name FORMAT A28
COLUMN schema_name   FORMAT A16
COLUMN space_mb      FORMAT 9999990.9
SELECT occupant_name                              AS occupant_name,
       schema_name                                AS schema_name,
       ROUND(space_usage_kbytes / 1024, 1)        AS space_mb
FROM   v$sysaux_occupants
WHERE  space_usage_kbytes IS NOT NULL
ORDER  BY space_usage_kbytes DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === SYSMAN repository internals (skipped automatically if not visible) ===
SET HEADING OFF
DECLARE
  v_present  NUMBER := 0;
  v_cnt      NUMBER;
  v_txt      VARCHAR2(4000);
  PROCEDURE run_kv(p_label VARCHAR2, p_sql VARCHAR2) IS
  BEGIN
    EXECUTE IMMEDIATE p_sql INTO v_cnt;
    DBMS_OUTPUT.PUT_LINE('KEYVAL ' || p_label || '=' || v_cnt);
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL ' || p_label || '=NA');
  END;
BEGIN
  SELECT COUNT(*) INTO v_present FROM all_users WHERE username = 'SYSMAN';
  IF v_present = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: SYSMAN not present; repository-internal metrics skipped.');
    RETURN;
  END IF;

  -- Total managed targets.
  run_kv('repo_total_targets',
    'SELECT COUNT(*) FROM sysman.mgmt_targets');

  -- Targets currently in a pending / broken availability state (best-effort view).
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT COUNT(*) FROM sysman.mgmt$availability WHERE end_collection_timestamp IS NULL '
      || 'AND availability_status NOT IN (''Target Up'')'
      INTO v_cnt;
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_targets_not_up=' || v_cnt);
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_targets_not_up=NA');
  END;

  -- Loader / collection backlog: rows queued in the receiver/loader (gc_metric_values
  -- staging) is the classic repo-health signal. Names differ by EM release; best-effort.
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT NVL(SUM(records_queued),0) FROM sysman.gc$loader_qstats'
      INTO v_cnt;
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_loader_backlog=' || v_cnt);
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_loader_backlog=NA');
  END;

  -- Open (un-cleared) alerts/incidents in the repository (best-effort).
  BEGIN
    EXECUTE IMMEDIATE
      'SELECT COUNT(*) FROM sysman.mgmt$alert_current'
      INTO v_cnt;
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_open_alerts=' || v_cnt);
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_open_alerts=NA');
  END;
END;
/
SET HEADING ON

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL sysaux_pct_used=' ||
       NVL(TO_CHAR(ROUND((df.bytes - NVL(fs.bytes,0)) / df.bytes * 100, 2)), 'NA')
FROM   (SELECT SUM(bytes) bytes FROM dba_data_files WHERE tablespace_name='SYSAUX') df,
       (SELECT SUM(bytes) bytes FROM dba_free_space WHERE tablespace_name='SYSAUX') fs;
SET HEADING ON

PROMPT === repository_health.sql complete ===
