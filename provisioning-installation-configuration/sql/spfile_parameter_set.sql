-- TIER: T2 | REVERSIBLE | set ONE init/spfile parameter (idempotent, captures old value for rollback)
-- Run via: connect_db provisioning spfile-param-set "@sql/spfile_parameter_set.sql"
-- Routed through the SQLcl MCP server (run-sql) on saved connection dba_ai_conn. mechanism: sqlcl-mcp
--
-- Caller DEFINEs before running:
--   DEFINE P_NAME  = <parameter_name>          (e.g. open_cursors)
--   DEFINE P_VALUE = <new_value>               (string; numbers/identifiers as-is)
--   DEFINE P_SCOPE = <BOTH|SPFILE|MEMORY>      (default BOTH; SPFILE for static params)
--   DEFINE P_QUOTE = <Y|N>                     (Y -> wrap value in single quotes; default N)
--   DEFINE P_COMMENT = <change ref/ticket>     (recorded in spfile COMMENT=; default 'oracle-dba provisioning')
--
-- Behaviour:
--   * Prints the CURRENT value first (this is the rollback value; capture it).
--   * If the running + spfile value already equals the desired value -> NOOP (exit 0, no change).
--   * Otherwise ALTER SYSTEM SET <name> = <value> SCOPE=<scope> COMMENT='...'.
--   * Reversible: to roll back, re-run with P_VALUE set to the OLD value printed below
--     (or for a non-default param, ALTER SYSTEM RESET <name> SCOPE=SPFILE).
--
-- Reversible-but-careful: some parameters only take effect after restart (SCOPE=SPFILE
-- or static). This script changes the spfile/memory value only; it NEVER bounces the
-- instance. The wrapper notes when a restart is required.
--
-- 19c vs 23ai: ALTER SYSTEM SET ... SCOPE / COMMENT syntax is identical. v$parameter /
-- v$spparameter are present in both. Some parameter NAMES differ (deprecated in 23ai);
-- the wrapper/runbook tracks deltas. This script is parameter-name agnostic.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN name        FORMAT A40
COLUMN value       FORMAT A60
COLUMN display_value FORMAT A60
COLUMN isspecified FORMAT A11

PROMPT === CURRENT running value (capture as ROLLBACK value) ===
SELECT name, display_value
FROM   v$parameter
WHERE  name = LOWER('&P_NAME');

PROMPT === CURRENT spfile value ===
SELECT sid, name, display_value, isspecified
FROM   v$spparameter
WHERE  name = LOWER('&P_NAME');

DECLARE
  v_name      VARCHAR2(128) := LOWER('&P_NAME');
  v_value     VARCHAR2(4000):= '&P_VALUE';
  v_scope     VARCHAR2(10)  := UPPER('&P_SCOPE');
  v_quote     VARCHAR2(1)   := UPPER('&P_QUOTE');
  v_comment   VARCHAR2(255) := '&P_COMMENT';
  v_cur_mem   VARCHAR2(4000);
  v_cur_spf   VARCHAR2(4000);
  v_cnt       INTEGER;
  v_lit       VARCHAR2(4000);
  v_stmt      VARCHAR2(4000);
BEGIN
  IF v_scope NOT IN ('BOTH','SPFILE','MEMORY') THEN v_scope := 'BOTH'; END IF;

  -- Confirm the parameter actually exists (avoid silently creating a typo'd no-op).
  SELECT COUNT(*) INTO v_cnt FROM v$parameter WHERE name = v_name;
  IF v_cnt = 0 THEN
    SELECT COUNT(*) INTO v_cnt FROM v$parameter WHERE name = v_name OR name LIKE v_name;
  END IF;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20001, 'Parameter "'||v_name||'" not found in v$parameter.');
  END IF;

  BEGIN
    SELECT display_value INTO v_cur_mem FROM v$parameter WHERE name = v_name AND ROWNUM = 1;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_cur_mem := NULL; END;
  BEGIN
    SELECT display_value INTO v_cur_spf FROM v$spparameter WHERE name = v_name AND ROWNUM = 1;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_cur_spf := NULL; END;

  -- Idempotency: already at desired value in the relevant scope(s) -> no-op.
  IF (v_scope = 'MEMORY' AND NVL(v_cur_mem,'~') = NVL(v_value,'~'))
     OR (v_scope = 'SPFILE' AND NVL(v_cur_spf,'~') = NVL(v_value,'~'))
     OR (v_scope = 'BOTH'   AND NVL(v_cur_mem,'~') = NVL(v_value,'~')
                            AND NVL(v_cur_spf,'~') = NVL(v_value,'~')) THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: '||v_name||' already = '||v_value||' in scope '||v_scope||'.');
    RETURN;
  END IF;

  IF v_quote = 'Y' THEN
    v_lit := ''''||REPLACE(v_value,'''','''''')||'''';
  ELSE
    v_lit := v_value;
  END IF;

  v_stmt := 'ALTER SYSTEM SET '||v_name||' = '||v_lit
            ||' COMMENT='''||REPLACE(v_comment,'''','''''')||''''
            ||' SCOPE='||v_scope;
  DBMS_OUTPUT.PUT_LINE('ACTION: '||v_stmt);
  EXECUTE IMMEDIATE v_stmt;
  DBMS_OUTPUT.PUT_LINE('OK: set '||v_name||' = '||v_value||' (scope '||v_scope||').');
END;
/

PROMPT === NEW values after change ===
SELECT name, display_value FROM v$parameter   WHERE name = LOWER('&P_NAME');
SELECT sid, name, display_value FROM v$spparameter WHERE name = LOWER('&P_NAME');
