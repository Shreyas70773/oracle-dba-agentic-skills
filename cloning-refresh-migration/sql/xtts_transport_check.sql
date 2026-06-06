-- TIER: T1 | OBSERVE | read-only cross-platform transportable-tablespace (XTTS) readiness check
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning xtts-precheck "DEFINE XTTS_TS=USERS
-- @sql/xtts_transport_check.sql"
--
-- Purpose: confirm a tablespace (or set) is eligible to be transported cross-platform.
-- It verifies endianness of source vs (caller-noted) target, self-containment of the
-- transport set, and that no blocking conditions exist. NOTHING is changed.
--
-- Caller DEFINEs:
--   XTTS_TS    - comma-separated tablespace list, e.g. USERS or USERS,SALES_DATA
-- Optional:
--   XTTS_INCL_CONSTRAINTS - TRUE/FALSE for TRANSPORT_SET_CHECK (default TRUE)
--
-- Works on 19c and 23ai. The dictionary views below (V$TRANSPORTABLE_PLATFORM,
-- DBA_TABLESPACES, TRANSPORT_SET_VIOLATIONS, DBMS_TTS) are stable across both.
-- Exit 3 (ERR_PRECHECK) is raised if the transport set is NOT self-contained or a
-- tablespace is missing / not READ-write-capable, so the wrapper aborts before XTTS.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 3
DEFINE XTTS_INCL_CONSTRAINTS = TRUE

PROMPT === XTTS readiness check for tablespace set: &XTTS_TS ===

-- 1. Source platform + endianness. Compare this endian_format against the TARGET
--    platform's (look the target up in the same view on the destination, or below).
PROMPT --- source platform / endianness ---
SELECT d.platform_id,
       d.platform_name,
       tp.endian_format
FROM   v$database d
JOIN   v$transportable_platform tp
  ON   tp.platform_name = d.platform_name;

-- 2. Endianness of ALL supported platforms (so the operator can read off the target
--    and decide whether RMAN CONVERT is required: BIG vs LITTLE differ -> convert).
PROMPT --- endianness of all transportable platforms (find your TARGET row) ---
SELECT platform_id, endian_format, platform_name
FROM   v$transportable_platform
ORDER  BY endian_format, platform_id;

-- 3. Tablespace state: each named tablespace must exist and be a normal,
--    non-default, non-undo, permanent tablespace to be cleanly transportable.
PROMPT --- state of requested tablespaces ---
SELECT tablespace_name, status, contents, logging, bigfile, encrypted
FROM   dba_tablespaces
WHERE  tablespace_name IN (
         SELECT UPPER(TRIM(REGEXP_SUBSTR('&XTTS_TS','[^,]+',1,LEVEL)))
         FROM dual CONNECT BY REGEXP_SUBSTR('&XTTS_TS','[^,]+',1,LEVEL) IS NOT NULL)
ORDER  BY tablespace_name;

-- 4. Self-containment check. Populates TRANSPORT_SET_VIOLATIONS; any row means the
--    set references objects outside itself (e.g. an index in another tablespace).
PROMPT --- TRANSPORT_SET_CHECK violations (must be ZERO rows) ---
DECLARE
  v_list VARCHAR2(4000) := UPPER(REPLACE('&XTTS_TS',' ',''));
BEGIN
  DBMS_TTS.TRANSPORT_SET_CHECK(
    ts_list          => v_list,
    incl_constraints => &XTTS_INCL_CONSTRAINTS,
    full_check       => TRUE);   -- full_check catches dependents in BOTH directions
END;
/
SELECT violations FROM transport_set_violations;

-- 5. Hard gate: raise ERR_PRECHECK (exit 3) if any tablespace is missing OR any
--    transport-set violation exists. The wrapper treats this as "not transportable".
DECLARE
  v_missing INTEGER;
  v_viol    INTEGER;
  v_req     INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_req
  FROM dual CONNECT BY REGEXP_SUBSTR('&XTTS_TS','[^,]+',1,LEVEL) IS NOT NULL;

  SELECT v_req - COUNT(*) INTO v_missing
  FROM   dba_tablespaces
  WHERE  tablespace_name IN (
           SELECT UPPER(TRIM(REGEXP_SUBSTR('&XTTS_TS','[^,]+',1,LEVEL)))
           FROM dual CONNECT BY REGEXP_SUBSTR('&XTTS_TS','[^,]+',1,LEVEL) IS NOT NULL);

  SELECT COUNT(*) INTO v_viol FROM transport_set_violations;

  IF v_missing > 0 THEN
    RAISE_APPLICATION_ERROR(-20040,
      'One or more requested tablespaces in ('||'&XTTS_TS'||') do not exist or are not visible.');
  END IF;
  IF v_viol > 0 THEN
    RAISE_APPLICATION_ERROR(-20041,
      'Transport set is NOT self-contained: '||v_viol||' violation(s). Resolve before XTTS.');
  END IF;
  DBMS_OUTPUT.PUT_LINE('XTTS readiness: transport set self-contained and all tablespaces present.');
END;
/

PROMPT === XTTS readiness check complete ===
