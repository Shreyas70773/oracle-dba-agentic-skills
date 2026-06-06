-- TIER: T1 | OBSERVE | read-only readiness for heterogeneous migration (non-Oracle source/target)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning hetero-check "DEFINE DBLINK=PGSRC
-- @sql/heterogeneous_gateway_check.sql"
--
-- Purpose: validate that the Oracle side is ready to pull from / push to a non-Oracle
-- database (PostgreSQL, SQL Server, MySQL, DB2, ...) via Oracle Database Gateway /
-- Heterogeneous Services (HS) over a database link, which is the in-DB mechanism that
-- backs heterogeneous migration / SQL Developer / GoldenGate non-Oracle staging.
-- It checks HS data dictionary, the named DB link, and round-trips a probe query.
-- NOTHING is changed.
--
-- Caller DEFINEs:
--   DBLINK - name of the database link pointing at the non-Oracle source/target,
--            e.g. PGSRC, MSSQL_FIN. The link itself is created by the gateway setup
--            (see runbook); credentials live in the link definition / wallet, not here.
--
-- Works on 19c and 23ai. HS_* dictionary and DBA_DB_LINKS are stable across both.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 3

PROMPT === Heterogeneous gateway readiness check via DB link: &DBLINK ===

-- 1. Does the named DB link exist and is it visible to this (wallet) user?
PROMPT --- DB link definition ---
SELECT owner, db_link, username, host, created
FROM   dba_db_links
WHERE  UPPER(db_link) LIKE UPPER('&DBLINK')||'%'
ORDER  BY owner, db_link;

-- 2. Heterogeneous Services capability tables (populated once the agent has been
--    contacted at least once). Empty here is a hint the gateway/listener is not wired.
PROMPT --- HS capabilities seen for this link (top 25) ---
SELECT * FROM (
  SELECT cap_number, context, value
  FROM   hs_class_caps
  ORDER  BY cap_number
) WHERE ROWNUM <= 25;

-- 3. Hard gate: link must exist, AND a probe query through it must succeed.
--    DUAL@link works against Oracle; for non-Oracle we probe a 1-row expression the
--    gateway can satisfy. A failure (ORA-28500/ORA-02019 etc.) -> exit 3 ERR_PRECHECK.
PROMPT --- live probe through the gateway (must return a row) ---
DECLARE
  v_cnt   INTEGER;
  v_probe INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_db_links
  WHERE UPPER(db_link) LIKE UPPER('&DBLINK')||'%';
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20060,
      'DB link matching "'||'&DBLINK'||'" does not exist. Create the gateway link first (see runbook).');
  END IF;

  -- Round-trip probe. Through the gateway, SELECT 1 FROM <heartbeat> works once HS is
  -- live; we fall back to DUAL@link which the gateway maps. Any HS/network error
  -- propagates and trips WHENEVER SQLERROR EXIT 3.
  EXECUTE IMMEDIATE 'SELECT 1 FROM DUAL@&DBLINK' INTO v_probe;
  DBMS_OUTPUT.PUT_LINE('Gateway probe through &DBLINK succeeded (returned '||v_probe||').');
END;
/

PROMPT === Heterogeneous gateway readiness check complete ===
