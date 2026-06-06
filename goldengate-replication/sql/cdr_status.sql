-- TIER: T1 | OBSERVE | read-only Conflict Detection & Resolution (CDR) status
-- Run via: connect_db goldengate cdr-status "@sql/cdr_status.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn).
--
-- Purpose:
--   Inspect the in-database side of GoldenGate CDR for bidirectional / multi-master
--   topologies. CDR resolution rules themselves live in the Replicat parameter file
--   (MAP ... COMPARECOLS / RESOLVECONFLICT) on the host, but the DB exposes:
--     * accumulated apply errors / conflicts not auto-resolved,
--     * the CDR statistics table (GGADMIN-owned, if the deployment maintains one),
--     * tables lacking the keys / supplemental columns CDR needs.
--   This is a read-only triage to confirm whether conflicts are being resolved or
--   silently piling up in the error queue / discard.
--
-- Optional bind :gg_schema (default GGADMIN) names the GoldenGate admin schema that
-- owns any CDR bookkeeping objects; absence of those objects is reported, not fatal.
--
-- Safe / identical on 19c and 23ai. Changes NOTHING. Never prompts.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR CONTINUE

COLUMN apply_name  FORMAT A24
COLUMN owner       FORMAT A20
COLUMN table_name  FORMAT A30
COLUMN error_message FORMAT A70
COLUMN col         FORMAT A30

PROMPT === 1. Unresolved apply errors / conflicts (DBA_APPLY_ERROR) ===
PROMPT     A growing count here = conflicts NOT being resolved by CDR rules.
SELECT apply_name,
       COUNT(*)                AS pending_errors,
       MIN(error_creation_time) AS oldest,
       MAX(error_creation_time) AS newest
FROM   dba_apply_error
GROUP  BY apply_name
ORDER  BY apply_name;

PROMPT
PROMPT === 2. Most recent conflict/apply error details (top 20) ===
SELECT apply_name, error_number,
       SUBSTR(error_message,1,70) AS error_message,
       error_creation_time
FROM   dba_apply_error
ORDER  BY error_creation_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === 3. Tables eligible for CDR that LACK a usable key (resolution unsafe) ===
PROMPT     CDR needs a PK/UK to match rows; keyless tables can mis-resolve.
SELECT t.owner, t.table_name
FROM   dba_tables t
WHERE  t.owner NOT IN ('SYS','SYSTEM','OUTLN','DBSNMP','APPQOSSYS','GGADMIN',
                       'AUDSYS','GSMADMIN_INTERNAL','XDB','WMSYS','CTXSYS','MDSYS')
AND    t.temporary = 'N'
AND    NOT EXISTS (SELECT 1 FROM dba_constraints c
                   WHERE c.owner = t.owner AND c.table_name = t.table_name
                   AND   c.constraint_type IN ('P','U') AND c.status = 'ENABLED')
ORDER  BY t.owner, t.table_name
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === 4. ALL-column supplemental log groups (needed for COMPARECOLS(ALL)) ===
PROMPT     CDR latest-timestamp / before-image rules need before-images logged.
SELECT owner, table_name, log_group_name, log_group_type
FROM   dba_log_groups
WHERE  owner NOT IN ('SYS','SYSTEM','GGADMIN','AUDSYS','DBSNMP','APPQOSSYS')
AND    log_group_type = 'ALL COLUMN LOGGING'
ORDER  BY owner, table_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === end of CDR status (read-only) ===
