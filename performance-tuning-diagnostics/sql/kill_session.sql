-- kill_session.sql
-- TIER: T2 | REVERSIBLE | terminate ONE blocking/runaway session
-- Run via SQLcl saved connection dba_ai_conn:  @kill_session.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- "Reversible" here means: killing a session ROLLS BACK its uncommitted work
-- (atomicity preserved) and the application can reconnect/retry — committed data
-- is untouched. It is NOT a structural/destructive operation. The wrapper still
-- gates it at T2 (--dry-run default, explicit --execute, plus an exact SID,SERIAL#
-- match check) so you never kill the wrong session.
--
-- Caller DEFINEs before running:
--   DEFINE K_SID    = <sid>          (required)
--   DEFINE K_SERIAL = <serial#>      (required)
--   DEFINE K_MODE   = IMMEDIATE | MARK   (default IMMEDIATE)
--       IMMEDIATE -> ALTER SYSTEM KILL SESSION ... IMMEDIATE (PMON cleans up now)
--       MARK      -> ALTER SYSTEM DISCONNECT SESSION ... IMMEDIATE  (post-transaction)
--
-- Safety: the block first re-verifies that the SID+SERIAL# still identify exactly
-- one live USER session (guards against the row aging out / SID reuse). If not, NOOP.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Kill session : sid=&K_SID serial=&K_SERIAL mode=&K_MODE ===

DECLARE
  v_sid    NUMBER       := TO_NUMBER('&K_SID');
  v_serial NUMBER       := TO_NUMBER('&K_SERIAL');
  v_mode   VARCHAR2(16) := UPPER('&K_MODE');
  v_cnt    INTEGER;
  v_user   VARCHAR2(128);
  v_stmt   VARCHAR2(200);
BEGIN
  IF v_mode IS NULL OR v_mode = '~NONE~' THEN v_mode := 'IMMEDIATE'; END IF;
  IF v_mode NOT IN ('IMMEDIATE','MARK') THEN
    RAISE_APPLICATION_ERROR(-20030, 'K_MODE must be IMMEDIATE or MARK');
  END IF;

  -- Re-verify the target still exists and is a USER session.
  SELECT COUNT(*), MAX(username) INTO v_cnt, v_user
  FROM   v$session
  WHERE  sid = v_sid AND serial# = v_serial AND type = 'USER';

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: no live USER session matches sid='||v_sid||
                         ' serial#='||v_serial||' (already gone or SID reused).');
    RETURN;
  END IF;

  IF v_mode = 'IMMEDIATE' THEN
    v_stmt := 'ALTER SYSTEM KILL SESSION '''||v_sid||','||v_serial||''' IMMEDIATE';
  ELSE
    -- DISCONNECT lets the current call finish then disconnects; useful for a runaway
    -- that you do not want to interrupt mid-statement but must remove.
    v_stmt := 'ALTER SYSTEM DISCONNECT SESSION '''||v_sid||','||v_serial||''' IMMEDIATE';
  END IF;

  EXECUTE IMMEDIATE v_stmt;
  DBMS_OUTPUT.PUT_LINE('OK: issued ['||v_stmt||'] for user '||NVL(v_user,'(n/a)')||'.');
END;
/

-- Echo the post-kill state (KILLED/MARKED or absent) for the wrapper postcheck.
PROMPT
PROMPT === Post-kill session state (V$SESSION) ===
COLUMN sid FORMAT 999990
COLUMN serial# FORMAT 9999990
COLUMN status FORMAT A12
COLUMN state  FORMAT A14
SELECT sid, serial#, status,
       CASE WHEN status = 'KILLED' THEN 'KILLED'
            WHEN status IS NULL     THEN 'GONE'
            ELSE status END AS state
FROM   v$session
WHERE  sid = TO_NUMBER('&K_SID') AND serial# = TO_NUMBER('&K_SERIAL');

PROMPT (no rows above == session fully removed; STATUS=KILLED == PMON cleaning up)
PROMPT === kill_session.sql complete ===
