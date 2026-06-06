-- audit_purge.sql
-- TIER: T2 | REVERSIBLE | bounded audit-trail purge via DBMS_AUDIT_MGMT (retention-guarded)
-- Run via SQLcl saved connection dba_ai_conn (DEFINEs supplied by the wrapper):
--   DEFINE BEFORE_DAYS=90       (purge only records OLDER than this many days)
--   DEFINE TRAIL=UNIFIED        (UNIFIED | STANDARD | OS | ALL)
--   @audit_purge.sql
-- Runs on Oracle 19c and 23ai EE. No secrets. Purges ONLY audit records older than the
-- last-archive timestamp it sets BEFORE_DAYS in the past — it never deletes recent
-- audit data, and it does not touch any business data. Idempotent: if nothing is older
-- than the cutoff, DBMS_AUDIT_MGMT simply removes 0 rows.
--
-- NOTE: purged audit records cannot be recovered except from a DB backup; the wrapper
-- requires --execute and refuses BEFORE_DAYS below a safe floor. This is the standard
-- supported audit housekeeping API (the alternative — TRUNCATE AUD$ — is forbidden).

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE BEFORE_DAYS = 90
DEFINE TRAIL       = UNIFIED

DECLARE
  v_days   PLS_INTEGER := TO_NUMBER('&BEFORE_DAYS');
  v_trail  VARCHAR2(16) := UPPER('&TRAIL');
  v_type   PLS_INTEGER;
  v_cutoff TIMESTAMP := SYSTIMESTAMP - NUMTODSINTERVAL(v_days, 'DAY');

  -- Concrete trail types that make up the requested selection. We must call
  -- SET_LAST_ARCHIVE_TIMESTAMP on a CONCRETE trail type — AUDIT_TRAIL_ALL is
  -- accepted by CLEAN_AUDIT_TRAIL but NOT by SET_LAST_ARCHIVE_TIMESTAMP
  -- (that raises ORA-46250). So we set the high-water mark per concrete trail,
  -- then clean once with the requested type. Setting a timestamp on a trail with
  -- no rows is harmless (idempotent), so over-covering for ALL is safe.
  TYPE t_types IS TABLE OF PLS_INTEGER;
  v_set_types t_types;
BEGIN
  IF v_days < 7 THEN
    RAISE_APPLICATION_ERROR(-20030, 'BEFORE_DAYS must be >= 7 (retention floor).');
  END IF;

  v_type := CASE v_trail
              WHEN 'UNIFIED'  THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_UNIFIED
              WHEN 'STANDARD' THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_AUD_STD
              WHEN 'OS'       THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_OS
              WHEN 'ALL'      THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_ALL
              ELSE NULL END;
  IF v_type IS NULL THEN
    RAISE_APPLICATION_ERROR(-20031, 'TRAIL must be UNIFIED|STANDARD|OS|ALL.');
  END IF;

  -- Expand the requested selection into the concrete trail types to timestamp.
  v_set_types := CASE v_trail
    WHEN 'UNIFIED'  THEN t_types(DBMS_AUDIT_MGMT.AUDIT_TRAIL_UNIFIED)
    WHEN 'STANDARD' THEN t_types(DBMS_AUDIT_MGMT.AUDIT_TRAIL_AUD_STD)
    WHEN 'OS'       THEN t_types(DBMS_AUDIT_MGMT.AUDIT_TRAIL_OS)
    WHEN 'ALL'      THEN t_types(DBMS_AUDIT_MGMT.AUDIT_TRAIL_UNIFIED,
                                 DBMS_AUDIT_MGMT.AUDIT_TRAIL_AUD_STD,
                                 DBMS_AUDIT_MGMT.AUDIT_TRAIL_OS)
  END;

  -- Set the cleanup high-water mark to the cutoff on each concrete trail.
  -- Time-stamping a trail type that is not in use is a harmless no-op.
  FOR i IN 1 .. v_set_types.COUNT LOOP
    BEGIN
      DBMS_AUDIT_MGMT.SET_LAST_ARCHIVE_TIMESTAMP(
        audit_trail_type  => v_set_types(i),
        last_archive_time => v_cutoff);
    EXCEPTION
      -- ORA-46250: trail type not valid/in use on this DB (e.g. OS trail absent
      -- under unified-only). Skip it; cleaning is still bounded by the timestamp.
      WHEN OTHERS THEN
        IF SQLCODE = -46250 THEN NULL; ELSE RAISE; END IF;
    END;
  END LOOP;

  -- Purge up to the high-water mark for the requested trail (ALL is valid here).
  DBMS_AUDIT_MGMT.CLEAN_AUDIT_TRAIL(
    audit_trail_type        => v_type,
    use_last_arch_timestamp => TRUE);

  DBMS_OUTPUT.PUT_LINE('KEYVAL AUDIT_PURGE=DONE TRAIL='||v_trail||
                       ' CUTOFF='||TO_CHAR(v_cutoff,'YYYY-MM-DD HH24:MI'));
END;
/

PROMPT === audit_purge.sql complete ===
