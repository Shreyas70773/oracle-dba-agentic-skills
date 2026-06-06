-- TIER: T1 | OBSERVE | parameter-baseline drift report (read-only)
-- Run via SQLcl MCP run-sql on dba_ai_conn (mechanism: sqlcl-mcp).
-- Wrapper invocation: connect_db provisioning param-baseline-check "@sql/parameter_baseline_check.sql"
--
-- Compares the running + spfile values of a list of parameters against desired
-- baseline values supplied by the wrapper as a temporary, in-session collection.
-- The wrapper builds the desired set from a baseline manifest (key=value lines) and
-- DEFINEs them as a single delimited string in BASELINE_CSV before running this file.
--
-- Caller DEFINEs:
--   DEFINE BASELINE_CSV = name1=val1|name2=val2|...   (| separated; = splits name/value)
--
-- Output: one row per baseline parameter with name, desired, running, spfile values
-- and a STATUS of MATCH / DRIFT / MISSING. Read-only — never changes anything.
-- Stable across 19c and 23ai (v$parameter / v$spparameter present in both; some
-- parameter NAMES are deprecated in 23ai — the report shows MISSING for those so the
-- operator can prune the baseline per version-notes.md).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

COLUMN parameter     FORMAT A34
COLUMN desired_value FORMAT A28
COLUMN running_value FORMAT A28
COLUMN spfile_value  FORMAT A28
COLUMN status        FORMAT A8

PROMPT === Parameter baseline drift report (desired vs running vs spfile) ===

DECLARE
  v_csv     VARCHAR2(4000) := '&BASELINE_CSV';
  v_pos     PLS_INTEGER := 1;
  v_next    PLS_INTEGER;
  v_pair    VARCHAR2(512);
  v_name    VARCHAR2(128);
  v_desired VARCHAR2(256);
  v_run     VARCHAR2(256);
  v_spf     VARCHAR2(256);
  v_status  VARCHAR2(8);
  v_drift   PLS_INTEGER := 0;

  PROCEDURE emit(p_name VARCHAR2, p_desired VARCHAR2, p_run VARCHAR2, p_spf VARCHAR2, p_status VARCHAR2) IS
  BEGIN
    DBMS_OUTPUT.PUT_LINE(RPAD(NVL(p_name,'?'),34)||' '||
                         RPAD(NVL(p_desired,'-'),28)||' '||
                         RPAD(NVL(p_run,'-'),28)||' '||
                         RPAD(NVL(p_spf,'-'),28)||' '||p_status);
  END;
BEGIN
  emit('PARAMETER','DESIRED_VALUE','RUNNING_VALUE','SPFILE_VALUE','STATUS');
  emit('----------------------------------','----------------------------',
       '----------------------------','----------------------------','--------');

  IF v_csv IS NULL OR v_csv = '' OR v_csv = '&'||'BASELINE_CSV' THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: no BASELINE_CSV supplied; nothing to compare.');
    RETURN;
  END IF;

  LOOP
    v_next := INSTR(v_csv, '|', v_pos);
    IF v_next = 0 THEN
      v_pair := SUBSTR(v_csv, v_pos);
    ELSE
      v_pair := SUBSTR(v_csv, v_pos, v_next - v_pos);
    END IF;

    IF v_pair IS NOT NULL AND INSTR(v_pair, '=') > 0 THEN
      v_name    := LOWER(TRIM(SUBSTR(v_pair, 1, INSTR(v_pair,'=') - 1)));
      v_desired := TRIM(SUBSTR(v_pair, INSTR(v_pair,'=') + 1));

      BEGIN SELECT display_value INTO v_run FROM v$parameter   WHERE name = v_name AND ROWNUM = 1;
      EXCEPTION WHEN NO_DATA_FOUND THEN v_run := NULL; END;
      BEGIN SELECT display_value INTO v_spf FROM v$spparameter WHERE name = v_name AND ROWNUM = 1;
      EXCEPTION WHEN NO_DATA_FOUND THEN v_spf := NULL; END;

      IF v_run IS NULL THEN
        v_status := 'MISSING';
        v_drift := v_drift + 1;
      ELSIF v_run = v_desired AND (v_spf IS NULL OR v_spf = v_desired) THEN
        v_status := 'MATCH';
      ELSE
        v_status := 'DRIFT';
        v_drift := v_drift + 1;
      END IF;

      emit(v_name, v_desired, v_run, v_spf, v_status);
    END IF;

    EXIT WHEN v_next = 0;
    v_pos := v_next + 1;
  END LOOP;

  DBMS_OUTPUT.PUT_LINE('SUMMARY: drift_or_missing='||v_drift);
END;
/

PROMPT === end of parameter baseline drift report ===
