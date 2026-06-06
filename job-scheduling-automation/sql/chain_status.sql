-- chain_status.sql
-- TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER job-chain inventory & run state
-- Run via SQLcl saved connection dba_ai_conn:  @chain_status.sql
-- Optionally scope to one chain:  DEFINE CHAIN_OWNER=HR  DEFINE CHAIN_NAME=ETL_CHAIN
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for idempotency probes / postchecks.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Default to wildcard '%' if not scoped, so the report is runnable as a fleet
-- view. The wrapper DEFINEs CHAIN_OWNER/CHAIN_NAME to scope to one chain; when
-- left at '%' the LIKE matches every chain.
DEFINE CHAIN_OWNER = "%"
DEFINE CHAIN_NAME  = "%"

PROMPT === Chains (DBA_SCHEDULER_CHAINS) ===
COLUMN owner       FORMAT A18
COLUMN chain_name  FORMAT A30
COLUMN rule_set    FORMAT A30
COLUMN enabled     FORMAT A8
COLUMN steps       FORMAT 99990
SELECT owner                                                    AS owner,
       chain_name                                               AS chain_name,
       rule_set_name                                            AS rule_set,
       enabled                                                  AS enabled,
       number_of_steps                                          AS steps
FROM   dba_scheduler_chains
WHERE  owner      LIKE UPPER('&CHAIN_OWNER')
  AND  chain_name LIKE UPPER('&CHAIN_NAME')
ORDER  BY owner, chain_name;

PROMPT
PROMPT === Chain steps (DBA_SCHEDULER_CHAIN_STEPS) ===
COLUMN chain_name FORMAT A26
COLUMN step_name  FORMAT A26
COLUMN program    FORMAT A40
COLUMN step_type  FORMAT A12
SELECT chain_name                                               AS chain_name,
       step_name                                                AS step_name,
       NVL(program_name, NVL(inner_chain_name, event_schedule_name)) AS program,
       CASE WHEN program_name      IS NOT NULL THEN 'PROGRAM'
            WHEN inner_chain_name  IS NOT NULL THEN 'CHAIN'
            WHEN event_schedule_name IS NOT NULL THEN 'EVENT'
            ELSE 'OTHER' END                                    AS step_type
FROM   dba_scheduler_chain_steps
WHERE  owner LIKE UPPER('&CHAIN_OWNER')
  AND  chain_name LIKE UPPER('&CHAIN_NAME')
ORDER  BY chain_name, step_name;

PROMPT
PROMPT === Chain rules (DBA_SCHEDULER_CHAIN_RULES) ===
COLUMN chain_name FORMAT A26
COLUMN rule_name  FORMAT A22
COLUMN condition  FORMAT A80
COLUMN action     FORMAT A50
SELECT chain_name                                               AS chain_name,
       rule_name                                                AS rule_name,
       SUBSTR(condition, 1, 200)                                AS condition,
       SUBSTR(action,    1, 200)                                AS action
FROM   dba_scheduler_chain_rules
WHERE  owner LIKE UPPER('&CHAIN_OWNER')
  AND  chain_name LIKE UPPER('&CHAIN_NAME')
ORDER  BY chain_name, rule_name;

PROMPT
PROMPT === Running chain step state (DBA_SCHEDULER_RUNNING_CHAINS) ===
COLUMN job_name  FORMAT A26
COLUMN chain_name FORMAT A24
COLUMN step_name FORMAT A24
COLUMN state     FORMAT A14
COLUMN error#    FORMAT 9999990
SELECT job_name                                                 AS job_name,
       chain_name                                               AS chain_name,
       step_name                                                AS step_name,
       state                                                    AS state,
       error#                                                   AS "ERROR#"
FROM   dba_scheduler_running_chains
WHERE  owner LIKE UPPER('&CHAIN_OWNER')
ORDER  BY job_name, step_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Summary KEYVAL lines (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL chain_exists=' ||
       CASE WHEN COUNT(*) > 0 THEN '1' ELSE '0' END
FROM   dba_scheduler_chains
WHERE  owner = UPPER('&CHAIN_OWNER') AND chain_name = UPPER('&CHAIN_NAME');
SELECT 'KEYVAL chain_enabled=' || NVL(MAX(enabled),'NA')
FROM   dba_scheduler_chains
WHERE  owner = UPPER('&CHAIN_OWNER') AND chain_name = UPPER('&CHAIN_NAME');
SELECT 'KEYVAL chain_steps=' || NVL(TO_CHAR(MAX(number_of_steps)),'0')
FROM   dba_scheduler_chains
WHERE  owner = UPPER('&CHAIN_OWNER') AND chain_name = UPPER('&CHAIN_NAME');
SELECT 'KEYVAL chain_rules=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_chain_rules
WHERE  owner = UPPER('&CHAIN_OWNER') AND chain_name = UPPER('&CHAIN_NAME');
SET HEADING ON

PROMPT === chain_status.sql complete ===
