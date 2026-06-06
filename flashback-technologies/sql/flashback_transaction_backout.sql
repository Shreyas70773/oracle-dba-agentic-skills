-- flashback_transaction_backout.sql
-- TIER: T2 | REVERSIBLE | DBMS_FLASHBACK.TRANSACTION_BACKOUT (undo a committed transaction)
-- Run via: connect_db flashback fb-txn "DEFINE FB_XID=... FB_OPT=... @sql/flashback_transaction_backout.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem.
--
-- Backs out one (or a chain of) committed transaction(s) by generating and applying
-- compensating DML, WITHOUT rewinding the whole database. Each wrapper invocation is its own
-- short-lived SQLcl session, so an "uncommitted, commit-it-in-a-later-run" workflow is
-- IMPOSSIBLE (uncommitted DML dies with the session). Therefore the safe T2 semantic is:
--   * FB_COMMIT=no  (DEFAULT): generate the backout, print the txn-state report, then ROLLBACK
--                   — a true what-if that persists NOTHING. Reversible because nothing changed.
--   * FB_COMMIT=yes          : generate the backout and COMMIT it in the SAME session (persist).
-- EXITCOMMIT is forced OFF so SQLcl's implicit commit-on-exit cannot silently persist a preview.
--
-- Caller DEFINEs (wrapper validates XID format upstream):
--   DEFINE FB_XID   = <transaction id>   -- e.g. '0A000C00B8030000'
--   DEFINE FB_OPT   = NOCASCADE | CASCADE | NOCASCADE_FORCE | NONCONFLICT_ONLY
--                     (default NOCASCADE: refuse if dependent txns exist — safest)
--   DEFINE FB_COMMIT = yes | no          -- yes: COMMIT the backout here; no (default): ROLLBACK
--                                        -- after the preview report (apply later with --commit).
--
-- Preconditions (enforced by the wrapper precheck; this script also re-checks min supp log):
--   * Supplemental logging enabled (MIN at least). If absent -> raise, do not attempt.
--   * FLASHBACK + SELECT ANY TRANSACTION + DBMS_FLASHBACK execute granted to dba_ai_conn.
--
-- Idempotency: if the transaction's effects are already reversed (TRANSACTION_BACKOUT finds
-- nothing to compensate, or the rows already match the backed-out state), DBMS_FLASHBACK
-- raises a benign condition we map to NOOP. A second run does not double-apply.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
-- CRITICAL: each wrapper call is its own SQLcl session and EXIT auto-commits by default.
-- Turn that OFF so the backout is NOT silently committed on exit — persistence is decided
-- ONLY by the explicit COMMIT/ROLLBACK in the block below, driven by FB_COMMIT.
SET EXITCOMMIT OFF
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  v_xid_arr SYS.XID_ARRAY;
  v_opt     NUMBER;
  v_min     VARCHAR2(8);
  v_optname VARCHAR2(32) := UPPER('&FB_OPT');
BEGIN
  -- Re-verify supplemental logging (MIN) — backout cannot work without it.
  SELECT supplemental_log_data_min INTO v_min FROM v$database;
  IF v_min NOT IN ('YES','IMPLICIT') THEN
    RAISE_APPLICATION_ERROR(-20030,
      'FAIL: minimal supplemental logging is OFF; TRANSACTION_BACKOUT requires it. '||
      'Enable deliberately: ALTER DATABASE ADD SUPPLEMENTAL LOG DATA; (+ PRIMARY KEY COLUMNS).');
  END IF;

  -- Map option name -> DBMS_FLASHBACK constant.
  v_opt := CASE v_optname
             WHEN 'CASCADE'          THEN DBMS_FLASHBACK.CASCADE
             WHEN 'NOCASCADE_FORCE'  THEN DBMS_FLASHBACK.NOCASCADE_FORCE
             WHEN 'NONCONFLICT_ONLY' THEN DBMS_FLASHBACK.NONCONFLICT_ONLY
             ELSE                         DBMS_FLASHBACK.NOCASCADE   -- safe default
           END;

  v_xid_arr := SYS.XID_ARRAY('&FB_XID');

  BEGIN
    DBMS_FLASHBACK.TRANSACTION_BACKOUT(
      numTxns   => 1,
      xids      => v_xid_arr,
      options   => v_opt);
    DBMS_OUTPUT.PUT_LINE('OK: TRANSACTION_BACKOUT generated compensating DML for XID &FB_XID (option '||v_optname||').');
  EXCEPTION
    WHEN OTHERS THEN
      -- ORA-55504 / ORA-55505 family: nothing to back out / already compensated -> NOOP.
      IF SQLCODE IN (-55504, -55505) THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: nothing to back out for XID &FB_XID (already reversed or no effect). SQLCODE='||SQLCODE);
        ROLLBACK;   -- nothing to keep; ensure a clean session
        RETURN;
      END IF;
      ROLLBACK;     -- abandon the partial/failed compensating DML before surfacing the error
      RAISE;
  END;
END;
/

PROMPT
PROMPT === Backout report just produced (within this txn, BEFORE commit/rollback) ===
PROMPT === DBA_FLASHBACK_TXN_STATE / DBA_FLASHBACK_TXN_REPORT ===
SET HEADING ON
COLUMN backout_mode FORMAT A16
SELECT xid, dependent_xid, backout_mode, TO_CHAR(start_timestamp,'YYYY-MM-DD HH24:MI:SS') start_ts
FROM   dba_flashback_txn_state
WHERE  xid = HEXTORAW('&FB_XID')
   OR  dependent_xid = HEXTORAW('&FB_XID');

-- Persist the backout ONLY when explicitly asked. Otherwise ROLLBACK so a no-commit run is a
-- true "what-if" that leaves the DB exactly as it was (the compensating DML, and the txn-state
-- row above, are discarded). This is the correct T2 semantic given each call is its own
-- session: "uncommitted across separate runs" is impossible, so default = generate+preview+rollback.
BEGIN
  IF UPPER('&FB_COMMIT') = 'YES' THEN
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('OK: backout COMMITTED (persisted).');
  ELSE
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('PREVIEW: backout generated and ROLLED BACK (nothing persisted). '||
      'Re-run with --commit / -Commit to apply it for real after reviewing the report above.');
  END IF;
END;
/

PROMPT === flashback_transaction_backout.sql complete ===
