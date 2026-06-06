-- result_cache_configure.sql
-- TIER: T2 | REVERSIBLE | configure server Result Cache (dynamic params), idempotent
-- Run via SQLcl saved connection dba_ai_conn through the result_cache wrapper (--dry-run default).
-- RESULT_CACHE_MODE and RESULT_CACHE_MAX_SIZE are DYNAMIC (ALTER SYSTEM ... no restart) and
-- fully reversible by re-running with the previous values. RESULT_CACHE_MAX_SIZE=0 disables it.
-- Runs on Oracle 19c and 23ai, EE. In multitenant, run in the intended PDB/CDB scope
-- (the wrapper connects via dba_ai_conn which is bound to the correct container).
--
-- Required DEFINEs (wrapper validates):
--   DEFINE RC_MODE     = MANUAL      -- MANUAL | FORCE  (MANUAL = only /*+ result_cache */ hints)
--   DEFINE RC_MAX_MB   = 64          -- RESULT_CACHE_MAX_SIZE in MB; 0 = disable
--   DEFINE RC_MAX_RESULT = 5         -- RESULT_CACHE_MAX_RESULT (% of cache one result may use)
--   DEFINE RC_SCOPE    = BOTH        -- BOTH | MEMORY | SPFILE (ALTER SYSTEM SCOPE)

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_mode      VARCHAR2(10) := UPPER('&RC_MODE');
  v_max_mb    NUMBER       := TO_NUMBER('&RC_MAX_MB');
  v_max_res   NUMBER       := TO_NUMBER('&RC_MAX_RESULT');
  v_scope     VARCHAR2(10) := UPPER('&RC_SCOPE');
  v_cur_mode  VARCHAR2(64);
  v_cur_size  VARCHAR2(64);
  v_max_bytes NUMBER;
  v_changed   BOOLEAN := FALSE;
BEGIN
  IF v_mode NOT IN ('MANUAL','FORCE') THEN
    RAISE_APPLICATION_ERROR(-20005,'KEYVAL outcome=fail reason=bad_rc_mode value='||v_mode);
  END IF;
  IF v_scope NOT IN ('BOTH','MEMORY','SPFILE') THEN
    RAISE_APPLICATION_ERROR(-20006,'KEYVAL outcome=fail reason=bad_scope value='||v_scope);
  END IF;

  v_max_bytes := v_max_mb * 1048576;

  SELECT value INTO v_cur_mode  FROM v$parameter WHERE name='result_cache_mode';
  SELECT value INTO v_cur_size  FROM v$parameter WHERE name='result_cache_max_size';

  -- Idempotent: only ALTER what differs.
  IF UPPER(v_cur_mode) <> v_mode THEN
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET result_cache_mode='''||v_mode||''' SCOPE='||v_scope;
    DBMS_OUTPUT.PUT_LINE('KEYVAL step=mode_set value='||v_mode);
    v_changed := TRUE;
  END IF;

  IF TO_NUMBER(v_cur_size) <> v_max_bytes THEN
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET result_cache_max_size='||v_max_bytes||' SCOPE='||v_scope;
    DBMS_OUTPUT.PUT_LINE('KEYVAL step=max_size_set value_bytes='||v_max_bytes);
    v_changed := TRUE;
  END IF;

  -- RESULT_CACHE_MAX_RESULT is dynamic too; always align it (cheap).
  EXECUTE IMMEDIATE 'ALTER SYSTEM SET result_cache_max_result='||v_max_res||' SCOPE='||v_scope;

  IF v_changed THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=result_cache_configured mode='||v_mode
      ||' max_mb='||v_max_mb||' max_result_pct='||v_max_res);
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_configured mode='||v_mode
      ||' max_mb='||v_max_mb);
  END IF;
END;
/

PROMPT === result_cache_configure.sql complete ===
