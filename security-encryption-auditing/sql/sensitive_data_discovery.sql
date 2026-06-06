-- sensitive_data_discovery.sql
-- TIER: T1 | OBSERVE | read-only sensitive-data discovery (metadata + light sampling)
-- Run via SQLcl saved connection dba_ai_conn:  @sensitive_data_discovery.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads ONLY the data dictionary (column names/comments) and
-- any already-defined Data Redaction / TSDP policies. It does NOT read table DATA, so
-- it cannot leak PII; it flags COLUMNS whose names match sensitive patterns.
--
-- This is the assessment side of "Sensitive data discovery" (L2). For deep content
-- scanning use Oracle Data Safe / DBMS_TSDP_MANAGE feature discovery (documented in
-- references/runbooks.md#tsdp), which is operator-driven.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Schemas to exclude (Oracle-maintained). Application schemas are what we want.
PROMPT === Candidate sensitive columns by name pattern — DBA_TAB_COLUMNS ===
COLUMN owner       FORMAT A20
COLUMN table_name  FORMAT A28
COLUMN column_name FORMAT A26
COLUMN data_type   FORMAT A14
COLUMN category    FORMAT A14
SELECT owner, table_name, column_name, data_type,
       CASE
         WHEN REGEXP_LIKE(column_name,'(SSN|SOCIAL|NATIONAL_ID|AADHAAR|TAX_ID)','i') THEN 'NATIONAL_ID'
         WHEN REGEXP_LIKE(column_name,'(CARD|CCN|PAN|CVV|IBAN|ACCOUNT_NO|ACCT)','i')  THEN 'FINANCIAL'
         WHEN REGEXP_LIKE(column_name,'(PASSWD|PASSWORD|PWD|SECRET|TOKEN|API_KEY)','i') THEN 'CREDENTIAL'
         WHEN REGEXP_LIKE(column_name,'(EMAIL|PHONE|MOBILE|ADDRESS|DOB|BIRTH|ZIP|POSTAL)','i') THEN 'CONTACT_PII'
         WHEN REGEXP_LIKE(column_name,'(SALARY|INCOME|COMPENSATION)','i') THEN 'FINANCIAL'
         ELSE 'OTHER'
       END AS category
FROM   dba_tab_columns
WHERE  owner NOT IN ('SYS','SYSTEM','OUTLN','XDB','GSMADMIN_INTERNAL','AUDSYS',
                     'DBSNMP','APPQOSSYS','CTXSYS','MDSYS','ORDSYS','OLAPSYS',
                     'WMSYS','LBACSYS','DVSYS','DVF','OJVMSYS','REMOTE_SCHEDULER_AGENT')
  AND  REGEXP_LIKE(column_name,
        '(SSN|SOCIAL|NATIONAL_ID|AADHAAR|TAX_ID|CARD|CCN|PAN|CVV|IBAN|ACCOUNT_NO|ACCT|'
      ||'PASSWD|PASSWORD|PWD|SECRET|TOKEN|API_KEY|EMAIL|PHONE|MOBILE|ADDRESS|DOB|BIRTH|'
      ||'ZIP|POSTAL|SALARY|INCOME|COMPENSATION)','i')
ORDER  BY owner, table_name, column_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Already-protected columns (Data Redaction) — REDACTION_COLUMNS ===
COLUMN object_owner FORMAT A20
COLUMN object_name  FORMAT A28
COLUMN column_name  FORMAT A26
COLUMN function_type FORMAT A16
SELECT object_owner, object_name, column_name, function_type
FROM   redaction_columns
ORDER  BY object_owner, object_name, column_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === TSDP sensitive types & protected columns — DBMS_TSDP catalog ===
COLUMN sensitive_type FORMAT A30
SELECT sensitive_type, COUNT(*) AS column_count
FROM   dba_tsdp_protection
GROUP  BY sensitive_type
ORDER  BY column_count DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL candidate_sensitive_columns=' || TO_CHAR(COUNT(*))
FROM   dba_tab_columns
WHERE  owner NOT IN ('SYS','SYSTEM','OUTLN','XDB','GSMADMIN_INTERNAL','AUDSYS',
                     'DBSNMP','APPQOSSYS','CTXSYS','MDSYS','ORDSYS','OLAPSYS',
                     'WMSYS','LBACSYS','DVSYS','DVF','OJVMSYS','REMOTE_SCHEDULER_AGENT')
  AND  REGEXP_LIKE(column_name,
        '(SSN|SOCIAL|NATIONAL_ID|AADHAAR|TAX_ID|CARD|CCN|PAN|CVV|IBAN|ACCOUNT_NO|ACCT|'
      ||'PASSWD|PASSWORD|PWD|SECRET|TOKEN|API_KEY|EMAIL|PHONE|MOBILE|ADDRESS|DOB|BIRTH|'
      ||'ZIP|POSTAL|SALARY|INCOME|COMPENSATION)','i');
SELECT 'KEYVAL redaction_protected_columns=' || TO_CHAR(COUNT(*)) FROM redaction_columns;
SET HEADING ON

PROMPT === sensitive_data_discovery.sql complete ===
