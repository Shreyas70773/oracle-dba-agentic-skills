-- configure_chain.sql
-- TIER: T2 | REVERSIBLE | create/define a DBMS_SCHEDULER job chain (idempotent)
-- Run via SQLcl saved connection dba_ai_conn. The .sh/.ps1 wrapper DEFINEs:
--   CHAIN_OWNER, CHAIN_NAME, RULE_SET (or '' for auto), COMMENTS,
--   and a wrapper-rendered set of STEP_* / RULE_* DEFINEs assembled into the
--   step/rule arrays below (the wrapper passes a small, fixed template; complex
--   multi-step chains are documented in references/runbooks.md#chain-build).
--
-- This template builds a canonical 2-step linear chain:
--   STEP1 (program P1) -> on SUCCEEDED -> STEP2 (program P2) -> END
-- plus a START rule. It is enough for the common "run B after A succeeds" case
-- and demonstrates the idempotent create pattern. For arbitrary DAGs the operator
-- extends the DEFINE_CHAIN_RULE / DEFINE_CHAIN_STEP calls per the runbook.
--
-- IDEMPOTENT: if the chain already exists this script makes NO change
-- (state=exists). It never DROPs a chain (drop is the T3 runbook #chain-drop).
-- Programs referenced by steps MUST already exist. No secrets.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE CHAIN_OWNER = "&CHAIN_OWNER"
DEFINE CHAIN_NAME  = "&CHAIN_NAME"
DEFINE STEP1_NAME  = "&STEP1_NAME"
DEFINE STEP1_PROG  = "&STEP1_PROG"
DEFINE STEP2_NAME  = "&STEP2_NAME"
DEFINE STEP2_PROG  = "&STEP2_PROG"
DEFINE COMMENTS    = "&COMMENTS"

DECLARE
  l_owner VARCHAR2(128) := UPPER('&CHAIN_OWNER');
  l_name  VARCHAR2(128) := UPPER('&CHAIN_NAME');
  l_full  VARCHAR2(257) := UPPER('&CHAIN_OWNER') || '.' || UPPER('&CHAIN_NAME');
  l_s1    VARCHAR2(128) := UPPER('&STEP1_NAME');
  l_s1p   VARCHAR2(257) := '&STEP1_PROG';
  l_s2    VARCHAR2(128) := UPPER('&STEP2_NAME');
  l_s2p   VARCHAR2(257) := '&STEP2_PROG';
  l_exists PLS_INTEGER;
  l_prog1  PLS_INTEGER;
  l_prog2  PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO l_exists
  FROM   dba_scheduler_chains WHERE owner = l_owner AND chain_name = l_name;
  IF l_exists > 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL chain_state=exists');
    DBMS_OUTPUT.PUT_LINE('RESULT: chain ' || l_full || ' already exists; no change (idempotent no-op).');
    RETURN;
  END IF;

  -- Step programs must already exist (chains reference, never create, programs).
  SELECT COUNT(*) INTO l_prog1 FROM dba_scheduler_programs
   WHERE owner||'.'||program_name = UPPER(l_s1p) OR program_name = UPPER(l_s1p);
  SELECT COUNT(*) INTO l_prog2 FROM dba_scheduler_programs
   WHERE owner||'.'||program_name = UPPER(l_s2p) OR program_name = UPPER(l_s2p);
  IF l_prog1 = 0 OR l_prog2 = 0 THEN
    RAISE_APPLICATION_ERROR(-20831,
      'step program(s) not found ('|| l_s1p ||', '|| l_s2p ||'). Create programs first; '
      || 'a chain references existing programs, it does not create them.');
  END IF;

  DBMS_SCHEDULER.CREATE_CHAIN(
    chain_name   => l_full,
    rule_set_name=> NULL,
    evaluation_interval => NULL,
    comments     => '&COMMENTS'
  );

  -- Steps
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP(l_full, l_s1, l_s1p);
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP(l_full, l_s2, l_s2p);

  -- Rules: start at STEP1; on STEP1 success run STEP2; on STEP2 success END.
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE(l_full, 'TRUE',
       'START ' || l_s1, 'RULE_START', 'start the chain at ' || l_s1);
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE(l_full,
       l_s1 || ' SUCCEEDED', 'START ' || l_s2, 'RULE_S1_OK', 'run ' || l_s2 || ' after ' || l_s1);
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE(l_full,
       l_s2 || ' SUCCEEDED', 'END', 'RULE_S2_OK', 'end chain after ' || l_s2);
  -- Fail the chain if either step errors (explicit, so it does not hang).
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE(l_full,
       l_s1 || ' ERROR OR ' || l_s2 || ' ERROR', 'END 1', 'RULE_FAIL', 'fail chain on any step error');

  DBMS_SCHEDULER.ENABLE(l_full);

  DBMS_OUTPUT.PUT_LINE('KEYVAL chain_state=created_enabled');
  DBMS_OUTPUT.PUT_LINE('RESULT: chain ' || l_full || ' created with steps ' || l_s1 ||
     ' -> ' || l_s2 || ' and enabled. Attach a job (job_type=CHAIN) to run it.');
END;
/

PROMPT === configure_chain.sql complete ===
