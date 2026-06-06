-- audit_trail_purge.sql
-- TIER: T2 | REVERSIBLE-BY-POLICY | purge Unified Audit trail older than a cutoff
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE AUD_RETENTION_DAYS=90 DEFINE AUD_SET_ARCHIVE=Y  then @audit_trail_purge.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- WHY T2 (reversible-by-policy / low-blast-radius): purging audit records only removes
-- audit HISTORY older than the cutoff; it never touches application data and cannot
-- affect a running workload. It is bounded: we set the "last archive timestamp" to the
-- retention cutoff and purge ONLY up to that timestamp (USE_LAST_ARCH_TIMESTAMP=TRUE),
-- so we can never delete audit newer than the requested window. Because audit deletion
-- can be irreversible, the wrapper forces dry-run first and the precheck reports the
-- exact row count that would be removed before a human approves --execute.
--
-- This targets the UNIFIED audit trail (AUDIT_TRAIL_UNIFIED), the 19c/23ai default. The
-- legacy AUD$/FGA trails can be purged by changing AUD_TRAIL_TYPE in the wrapper.
--
-- Idempotent: if nothing predates the cutoff the purge removes 0 rows (no-op). Re-run safe.
--
-- DEFINE AUD_RETENTION_DAYS  keep this many days; purge older (default 90)
-- DEFINE AUD_SET_ARCHIVE     Y|N set last-archive-timestamp to the cutoff first (default Y)
-- DEFINE AUD_TRAIL_TYPE      AUDIT_TRAIL_UNIFIED | AUDIT_TRAIL_AUD_STD | AUDIT_TRAIL_FGA_STD
--                            | AUDIT_TRAIL_ALL  (default AUDIT_TRAIL_UNIFIED)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE AUD_RETENTION_DAYS = 90
DEFINE AUD_SET_ARCHIVE    = Y
DEFINE AUD_TRAIL_TYPE     = AUDIT_TRAIL_UNIFIED

PROMPT === Unified audit trail size BEFORE — UNIFIED_AUDIT_TRAIL ===
SET HEADING OFF
SELECT 'KEYVAL audit_rows_total_before=' || TO_CHAR(COUNT(*)) FROM unified_audit_trail;
SELECT 'KEYVAL audit_rows_older_than_cutoff=' || TO_CHAR(COUNT(*))
FROM   unified_audit_trail
WHERE  event_timestamp < SYSTIMESTAMP - NUMTODSINTERVAL(TO_NUMBER('&&AUD_RETENTION_DAYS'),'DAY');
SET HEADING ON

DECLARE
  v_ret       NUMBER       := TO_NUMBER('&&AUD_RETENTION_DAYS');
  v_set_arch  VARCHAR2(1)  := UPPER('&&AUD_SET_ARCHIVE');
  v_trail     VARCHAR2(40) := UPPER('&&AUD_TRAIL_TYPE');
  v_cutoff    TIMESTAMP    := SYSTIMESTAMP - NUMTODSINTERVAL(v_ret,'DAY');
  v_before    PLS_INTEGER;
  v_after     PLS_INTEGER;
  v_type      PLS_INTEGER;
BEGIN
  v_type := CASE v_trail
              WHEN 'AUDIT_TRAIL_AUD_STD' THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_AUD_STD
              WHEN 'AUDIT_TRAIL_FGA_STD' THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_FGA_STD
              WHEN 'AUDIT_TRAIL_ALL'     THEN DBMS_AUDIT_MGMT.AUDIT_TRAIL_ALL
              ELSE DBMS_AUDIT_MGMT.AUDIT_TRAIL_UNIFIED
            END;

  SELECT COUNT(*) INTO v_before FROM unified_audit_trail WHERE event_timestamp < v_cutoff;
  IF v_before = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL audit_purged_rows=0');
    DBMS_OUTPUT.PUT_LINE('No audit records older than '||v_ret||'d; no-op.');
    RETURN;
  END IF;

  -- Bound the purge: only records up to the cutoff (never anything newer).
  IF v_set_arch = 'Y' THEN
    DBMS_AUDIT_MGMT.SET_LAST_ARCHIVE_TIMESTAMP(
      audit_trail_type  => v_type,
      last_archive_time => v_cutoff);
  END IF;

  DBMS_AUDIT_MGMT.CLEAN_AUDIT_TRAIL(
    audit_trail_type        => v_type,
    use_last_arch_timestamp => TRUE);

  SELECT COUNT(*) INTO v_after FROM unified_audit_trail WHERE event_timestamp < v_cutoff;
  DBMS_OUTPUT.PUT_LINE('KEYVAL audit_purged_rows=' || TO_CHAR(v_before - v_after));
  DBMS_OUTPUT.PUT_LINE('Purged unified audit older than '||TO_CHAR(v_cutoff)||'.');
END;
/

PROMPT === Unified audit trail size AFTER (postcheck) — UNIFIED_AUDIT_TRAIL ===
SET HEADING OFF
SELECT 'KEYVAL audit_rows_total_after=' || TO_CHAR(COUNT(*)) FROM unified_audit_trail;
SET HEADING ON

PROMPT === audit_trail_purge.sql complete ===
