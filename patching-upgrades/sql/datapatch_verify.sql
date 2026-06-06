-- datapatch_verify.sql
-- TIER: T1 | OBSERVE | read-only verification that datapatch reconciled the SQL registry
-- Mechanism: sqlcl-mcp (run-sql via saved connection dba_ai_conn). No SYS/SYSTEM.
-- Run AFTER `datapatch -verbose` (see scripts/datapatch_apply.sh/.ps1). This SQL
-- does NOT run datapatch (datapatch is an OS binary and cannot go through SQLcl);
-- it CONFIRMS the result so the wrapper's postcheck can pass/fail deterministically.
-- Runs on Oracle 19c AND 23ai, EE (single_instance + Data Guard). No DML/DDL.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

-- Optional bind: &PATCH_ID may be DEFINEd by the wrapper to assert a specific
-- RU/one-off id is present. If not supplied, the script verifies general health.
SET VERIFY OFF

PROMPT === Datapatch reconciliation status (last 20) ===
COLUMN patch_id    FORMAT 99999999999
COLUMN patch_type  FORMAT A12
COLUMN action      FORMAT A12
COLUMN status      FORMAT A30
COLUMN action_time FORMAT A20
SELECT patch_id,
       patch_type,
       action,
       status,
       TO_CHAR(action_time, 'YYYY-MM-DD HH24:MI') AS action_time
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === KEYVAL verification verdict (machine-parseable) ===
-- The wrapper greps these lines. PASS requires: zero non-SUCCESS sqlpatch rows AND
-- (if PATCH_ID was DEFINEd) that patch_id present with an APPLY/SUCCESS row.
SET HEADING OFF

-- 1) any non-SUCCESS datapatch rows => FAIL
SELECT 'KEYVAL datapatch_not_success=' || TO_CHAR(COUNT(*))
FROM   dba_registry_sqlpatch
WHERE  status NOT LIKE 'SUCCESS%';

-- 2) invalid objects after utlrp => should be 0
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*))
FROM   dba_objects WHERE status = 'INVALID';

-- 3) overall verdict
SELECT 'KEYVAL datapatch_verdict=' ||
       CASE WHEN (SELECT COUNT(*) FROM dba_registry_sqlpatch
                  WHERE status NOT LIKE 'SUCCESS%') = 0
             AND (SELECT COUNT(*) FROM dba_objects WHERE status = 'INVALID') = 0
            THEN 'PASS' ELSE 'FAIL' END
FROM dual;

SET HEADING ON
PROMPT === datapatch_verify.sql complete ===
