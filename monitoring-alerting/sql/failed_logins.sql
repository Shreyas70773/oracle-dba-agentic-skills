-- failed_logins.sql
-- TIER: T1 | OBSERVE | read-only failed-login / brute-force monitor
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @failed_logins.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Surfaces failed authentication and locked accounts only.
--
-- Source priority: Unified Audit (UNIFIED_AUDIT_TRAIL) is the modern, default trail
-- in 19c+/23ai. We also fall back to DBA_AUDIT_SESSION when traditional audit is in
-- use. Both blocks are wrapped so a disabled trail does not abort the report.
--
-- NOTE on bind window: &&LOOKBACK_HOURS is substituted by the wrapper (default 24).
-- If run by hand, DEFINE it first or accept the default below.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE LOOKBACK_HOURS = 24
-- Allow wrapper override: a leading "DEFINE LOOKBACK_HOURS=N" can be piped before @.

PROMPT === Currently LOCKED accounts — DBA_USERS ===
COLUMN username        FORMAT A30
COLUMN account_status  FORMAT A22
COLUMN lock_date       FORMAT A18
SELECT username,
       account_status,
       TO_CHAR(lock_date, 'YYYY-MM-DD HH24:MI') AS lock_date
FROM   dba_users
WHERE  account_status LIKE '%LOCKED%'
ORDER  BY lock_date DESC NULLS LAST, username
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Failed logins via Unified Audit (last &&LOOKBACK_HOURS h) — UNIFIED_AUDIT_TRAIL ===
-- Unified Audit logon failures: action_name='LOGON' and return code <> 0.
-- Wrapped so an unavailable/empty unified trail prints a note instead of erroring.
SET HEADING ON
DECLARE
  v_cnt NUMBER := 0;
BEGIN
  EXECUTE IMMEDIATE
    'SELECT COUNT(*) FROM unified_audit_trail ' ||
    'WHERE action_name = ''LOGON'' AND return_code <> 0 ' ||
    '  AND event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(' || &&LOOKBACK_HOURS || ', ''HOUR'')'
    INTO v_cnt;
  DBMS_OUTPUT.PUT_LINE('KEYVAL failed_logins_unified=' || v_cnt);
EXCEPTION WHEN OTHERS THEN
  DBMS_OUTPUT.PUT_LINE('KEYVAL failed_logins_unified=NA  (unified audit not available: ' || SQLERRM || ')');
END;
/

COLUMN dbusername   FORMAT A24
COLUMN userhost     FORMAT A26
COLUMN client_ip    FORMAT A20
COLUMN attempts     FORMAT 9999990
COLUMN last_seen    FORMAT A20
SET HEADING ON
DECLARE
  CURSOR c IS
    SELECT * FROM (
      SELECT dbusername,
             userhost,
             NVL(authentication_type, '-') AS auth_type,
             COUNT(*) AS attempts,
             TO_CHAR(MAX(event_timestamp), 'YYYY-MM-DD HH24:MI') AS last_seen
      FROM   unified_audit_trail
      WHERE  action_name = 'LOGON'
        AND  return_code <> 0
        AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&&LOOKBACK_HOURS, 'HOUR')
      GROUP  BY dbusername, userhost, authentication_type
      ORDER  BY attempts DESC
    ) WHERE ROWNUM <= 50;
BEGIN
  DBMS_OUTPUT.PUT_LINE(RPAD('DBUSER',24)||' '||RPAD('USERHOST',26)||' '||RPAD('AUTH',14)||' ATTEMPTS LAST_SEEN');
  FOR r IN c LOOP
    DBMS_OUTPUT.PUT_LINE(RPAD(NVL(r.dbusername,'-'),24)||' '||RPAD(NVL(r.userhost,'-'),26)||' '||
                         RPAD(r.auth_type,14)||' '||LPAD(r.attempts,8)||' '||r.last_seen);
  END LOOP;
EXCEPTION WHEN OTHERS THEN
  DBMS_OUTPUT.PUT_LINE('-- unified_audit_trail detail unavailable: ' || SQLERRM);
END;
/

PROMPT
PROMPT === Fallback: traditional audit failed logons (last &&LOOKBACK_HOURS h) — DBA_AUDIT_SESSION ===
DECLARE
  v_cnt NUMBER := 0;
BEGIN
  EXECUTE IMMEDIATE
    'SELECT COUNT(*) FROM dba_audit_session ' ||
    'WHERE returncode <> 0 ' ||
    '  AND timestamp > SYSDATE - (' || &&LOOKBACK_HOURS || '/24)'
    INTO v_cnt;
  DBMS_OUTPUT.PUT_LINE('KEYVAL failed_logins_traditional=' || v_cnt);
EXCEPTION WHEN OTHERS THEN
  DBMS_OUTPUT.PUT_LINE('KEYVAL failed_logins_traditional=NA  (traditional audit not available: ' || SQLERRM || ')');
END;
/

PROMPT
PROMPT === Summary (KEYVAL lines emitted above via DBMS_OUTPUT) ===
PROMPT === failed_logins.sql complete ===
