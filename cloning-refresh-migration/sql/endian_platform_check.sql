-- TIER: T1 | OBSERVE | read-only endianness / platform inventory for cross-platform migration
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning endian-check "DEFINE TGT_PLATFORM=Linux x86 64-bit
-- @sql/endian_platform_check.sql"
--
-- Purpose: report the SOURCE platform endianness and compare it against a named
-- TARGET platform so the operator knows whether an ENDIAN CONVERSION (RMAN CONVERT /
-- Data Pump full transportable) is required. Same endian => no datafile conversion;
-- different endian => CONVERT every transported datafile. NOTHING is changed.
--
-- Caller DEFINEs (optional):
--   TGT_PLATFORM - exact platform_name as shown in V$TRANSPORTABLE_PLATFORM,
--                  e.g. 'Linux x86 64-bit', 'Microsoft Windows x86 64-bit',
--                       'Solaris[tm] OE (64-bit)', 'AIX-Based Systems (64-bit)'
--                  If omitted, only the source side + full inventory is printed.
--
-- Works on 19c and 23ai (V$TRANSPORTABLE_PLATFORM / V$DATABASE stable across both).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 3
DEFINE TGT_PLATFORM = ''

PROMPT === Endianness / platform check ===

-- 1. Source platform + endianness.
PROMPT --- SOURCE platform ---
SELECT d.platform_id,
       d.platform_name        AS source_platform,
       tp.endian_format       AS source_endian
FROM   v$database d
JOIN   v$transportable_platform tp ON tp.platform_name = d.platform_name;

-- 2. Full endianness inventory (reference table for choosing/validating a target).
PROMPT --- all transportable platforms ---
SELECT platform_id, endian_format, platform_name
FROM   v$transportable_platform
ORDER  BY endian_format, platform_id;

-- 3. If a TARGET platform was supplied, compute the convert decision explicitly.
PROMPT --- conversion decision (source vs target) ---
DECLARE
  v_src_endian v$transportable_platform.endian_format%TYPE;
  v_tgt_endian v$transportable_platform.endian_format%TYPE;
  v_tgt        VARCHAR2(200) := TRIM('&TGT_PLATFORM');
BEGIN
  SELECT tp.endian_format
    INTO v_src_endian
  FROM   v$database d
  JOIN   v$transportable_platform tp ON tp.platform_name = d.platform_name;

  IF v_tgt IS NULL OR v_tgt = '' THEN
    DBMS_OUTPUT.PUT_LINE('No TGT_PLATFORM supplied. Source endian = '||v_src_endian||
      '. Re-run with DEFINE TGT_PLATFORM=<exact platform_name> for a convert decision.');
    RETURN;
  END IF;

  BEGIN
    SELECT endian_format INTO v_tgt_endian
    FROM   v$transportable_platform
    WHERE  platform_name = v_tgt;
  EXCEPTION WHEN NO_DATA_FOUND THEN
    RAISE_APPLICATION_ERROR(-20050,
      'Target platform "'||v_tgt||'" not found in V$TRANSPORTABLE_PLATFORM. '||
      'Use an EXACT platform_name from the inventory above.');
  END;

  DBMS_OUTPUT.PUT_LINE('SOURCE endian = '||v_src_endian||' ; TARGET endian = '||v_tgt_endian);
  IF v_src_endian = v_tgt_endian THEN
    DBMS_OUTPUT.PUT_LINE('DECISION: SAME endian. No RMAN datafile CONVERT required '||
      '(metadata transport / Data Pump still applies).');
  ELSE
    DBMS_OUTPUT.PUT_LINE('DECISION: DIFFERENT endian. RMAN CONVERT (or incremental-'||
      'backup XTTS conversion) of EVERY transported datafile IS REQUIRED.');
  END IF;
END;
/

PROMPT === Endianness / platform check complete ===
