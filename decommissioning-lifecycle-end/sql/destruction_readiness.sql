-- destruction_readiness.sql
-- TIER: T1 | OBSERVE | read-only secure-destruction readiness + evidence snapshot
-- Run via SQLcl saved connection dba_ai_conn:  @destruction_readiness.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets (never prints key material).
--
-- Purpose: gather the evidence needed BEFORE secure data destruction so the operator
-- can choose and prove a method:
--   * TDE tablespace encryption state -> crypto-erase (destroy the TDE master key) is
--     a valid sanitization method ONLY if ALL retained data is encrypted.
--   * Datafile / tablespace layout -> what must be physically wiped at the OS layer.
-- The destruction itself (key destruction, OS secure wipe, media shredding) is a
-- TIER-3 runbook action (references/runbooks.md#secure-destruction). This script
-- NEVER destroys anything and never exports keys.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === TDE keystore status (V$ENCRYPTION_WALLET) — no key material shown ===
COLUMN wrl_type   FORMAT A10
COLUMN status     FORMAT A16
COLUMN wallet_type FORMAT A16
COLUMN keystore_mode FORMAT A14
SELECT wrl_type, status, wallet_type, keystore_mode
FROM   v$encryption_wallet;

PROMPT
PROMPT === Encrypted tablespaces (crypto-erase candidates) — V$ENCRYPTED_TABLESPACES ===
COLUMN ts_name      FORMAT A30
COLUMN encryptionalg FORMAT A14
COLUMN status       FORMAT A12
SELECT t.name AS ts_name, e.encryptionalg, e.status
FROM   v$encrypted_tablespaces e
JOIN   v$tablespace t ON t.ts# = e.ts#
ORDER  BY t.name;

PROMPT
PROMPT === ALL permanent tablespaces and whether they are encrypted ===
COLUMN tablespace_name FORMAT A30
COLUMN encrypted       FORMAT A10
COLUMN status          FORMAT A10
SELECT tablespace_name, encrypted, status
FROM   dba_tablespaces
WHERE  contents = 'PERMANENT'
ORDER  BY encrypted, tablespace_name;

PROMPT
PROMPT === Datafiles to be physically wiped on destruction (paths only) ===
COLUMN file_name FORMAT A80
COLUMN size_gb   FORMAT 999990.99
SELECT file_name, ROUND(bytes/1073741824,2) AS size_gb
FROM   dba_data_files
ORDER  BY file_name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL tde_wallet_status=' || NVL(MAX(status),'NONE') FROM v$encryption_wallet;
SELECT 'KEYVAL encrypted_tablespaces=' || TO_CHAR(COUNT(*)) FROM v$encrypted_tablespaces;
SELECT 'KEYVAL permanent_tablespaces=' || TO_CHAR(COUNT(*))
  FROM dba_tablespaces WHERE contents = 'PERMANENT';
SELECT 'KEYVAL unencrypted_permanent_ts=' || TO_CHAR(COUNT(*))
  FROM dba_tablespaces WHERE contents = 'PERMANENT' AND encrypted = 'NO';
SELECT 'KEYVAL datafile_count=' || TO_CHAR(COUNT(*)) FROM dba_data_files;
-- crypto_erase_viable=YES only when every permanent tablespace is encrypted.
SELECT 'KEYVAL crypto_erase_viable=' ||
       CASE WHEN COUNT(*) = 0 THEN 'YES' ELSE 'NO' END
  FROM dba_tablespaces WHERE contents = 'PERMANENT' AND encrypted = 'NO';
SET HEADING ON

PROMPT === destruction_readiness.sql complete ===
