-- repository_dictionary.sql
-- TIER: T1 | OBSERVE | read-only OEM repository inventory (targets, agents, templates, blackouts)
-- Run via SQLcl saved connection dba_ai_conn:  @repository_dictionary.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- 100% read-only against the SYSMAN MGMT$ public views. No DML/DDL, no secrets.
-- Every section is wrapped so a connection that cannot see SYSMAN simply prints a
-- note and continues (never errors). Use emcli (scripts/*.sh|.ps1) to MUTATE; this
-- file only READS the repository's idea of the fleet, which underpins idempotency
-- probes for the emcli wrappers.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === OEM managed targets (SYSMAN.MGMT$TARGET) ===
SET HEADING OFF
DECLARE
  v_present NUMBER := 0;
BEGIN
  SELECT COUNT(*) INTO v_present FROM all_users WHERE username='SYSMAN';
  IF v_present = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: SYSMAN schema not visible from dba_ai_conn; '
      || 'repository inventory cannot be read here. Run this on the repository DB '
      || 'with a connection that can see the SYSMAN MGMT$ views.');
  END IF;
END;
/
SET HEADING ON

-- Inventory the managed estate. NOTE: MGMT$TARGET does not carry a live
-- availability/up-down status column (that lives in MGMT$AVAILABILITY); we report
-- the managing agent (emd_url) here, which is stable across EM releases, rather
-- than mislabel an internal type-qualifier as "status".
COLUMN target_name FORMAT A40
COLUMN target_type FORMAT A28
COLUMN host_name   FORMAT A26
COLUMN managing_agent FORMAT A44
SELECT target_name        AS target_name,
       target_type        AS target_type,
       host_name          AS host_name,
       emd_url            AS managing_agent
FROM   sysman.mgmt$target
ORDER  BY target_type, target_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Management Agents and their reachability (SYSMAN.MGMT$TARGET where type='oracle_emd') ===
COLUMN agent           FORMAT A44
COLUMN host_name       FORMAT A30
COLUMN emd_url         FORMAT A60
SELECT target_name     AS agent,
       host_name       AS host_name,
       emd_url         AS emd_url
FROM   sysman.mgmt$target
WHERE  target_type = 'oracle_emd'
ORDER  BY target_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Active / scheduled blackouts (SYSMAN.MGMT$BLACKOUTS) ===
COLUMN blackout_name FORMAT A36
COLUMN status        FORMAT A14
COLUMN start_time    FORMAT A20
COLUMN end_time      FORMAT A20
SELECT blackout_name                                   AS blackout_name,
       status                                          AS status,
       TO_CHAR(start_time, 'YYYY-MM-DD HH24:MI')       AS start_time,
       TO_CHAR(end_time,   'YYYY-MM-DD HH24:MI')       AS end_time
FROM   sysman.mgmt$blackouts
ORDER  BY start_time DESC NULLS LAST
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Monitoring templates (SYSMAN.MGMT$TEMPLATES) ===
COLUMN template_name FORMAT A40
COLUMN target_type   FORMAT A26
COLUMN owner         FORMAT A18
SELECT template_name                                   AS template_name,
       target_type                                     AS target_type,
       owner                                           AS owner,
       TO_CHAR(last_modified_date, 'YYYY-MM-DD HH24:MI') AS last_modified
FROM   sysman.mgmt$templates
ORDER  BY target_type, template_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Inventory summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
DECLARE
  v_present NUMBER := 0;
  v_cnt     NUMBER;
  PROCEDURE kv(p_label VARCHAR2, p_sql VARCHAR2) IS
  BEGIN
    EXECUTE IMMEDIATE p_sql INTO v_cnt;
    DBMS_OUTPUT.PUT_LINE('KEYVAL ' || p_label || '=' || v_cnt);
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL ' || p_label || '=NA');
  END;
BEGIN
  SELECT COUNT(*) INTO v_present FROM all_users WHERE username='SYSMAN';
  IF v_present = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL repo_visible=0');
    RETURN;
  END IF;
  DBMS_OUTPUT.PUT_LINE('KEYVAL repo_visible=1');
  kv('total_targets',          'SELECT COUNT(*) FROM sysman.mgmt$target');
  kv('total_agents',           'SELECT COUNT(*) FROM sysman.mgmt$target WHERE target_type=''oracle_emd''');
  kv('active_blackouts',       'SELECT COUNT(*) FROM sysman.mgmt$blackouts WHERE status IN (''Started'',''In Effect'')');
  kv('monitoring_templates',   'SELECT COUNT(*) FROM sysman.mgmt$templates');
  -- Live availability (the genuine up/down status, from MGMT$AVAILABILITY, not
  -- MGMT$TARGET). Best-effort: NA if the view/column shape differs by EM release.
  kv('targets_not_up',         'SELECT COUNT(*) FROM sysman.mgmt$availability '
                            || 'WHERE end_collection_timestamp IS NULL '
                            || 'AND availability_status <> ''Target Up''');
END;
/
SET HEADING ON

PROMPT === repository_dictionary.sql complete ===
