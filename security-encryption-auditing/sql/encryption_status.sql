-- encryption_status.sql
-- TIER: T1 | OBSERVE | read-only TDE keystore / wallet / encrypted-object status
-- Run via SQLcl saved connection dba_ai_conn:  @encryption_status.sql
-- Runs on Oracle 19c and 23ai EE. No DML/DDL. No secrets (reads metadata only — never
-- key material). Used as the read-only precheck for the TDE / wallet / key-rotation
-- runbooks (references/runbooks.md) and standalone to report encryption posture.
--
-- All views below exist on 19c and 23ai. In a CDB, V$ENCRYPTION_WALLET shows one
-- row per container; the report shows the connected container's view.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Keystore (wallet) state — V$ENCRYPTION_WALLET ===
COLUMN wrl_type     FORMAT A10
COLUMN wallet_type  FORMAT A18
COLUMN status       FORMAT A18
COLUMN wrl_parameter FORMAT A70
SELECT wrl_type, status, wallet_type,
       wrl_parameter
FROM   v$encryption_wallet;

PROMPT
PROMPT === Master encryption keys present — V$ENCRYPTION_KEYS (key id + activation) ===
COLUMN key_id          FORMAT A52
COLUMN creation_time   FORMAT A22
COLUMN activation_time FORMAT A22
SELECT key_id,
       TO_CHAR(creation_time,  'YYYY-MM-DD HH24:MI') AS creation_time,
       TO_CHAR(activation_time,'YYYY-MM-DD HH24:MI') AS activation_time,
       activating_dbid
FROM   v$encryption_keys
ORDER  BY creation_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === TDE-encrypted tablespaces — V$ENCRYPTED_TABLESPACES + DBA_TABLESPACES ===
COLUMN name           FORMAT A24
COLUMN encryptionalg  FORMAT A14
COLUMN status         FORMAT A12
SELECT t.name, e.encryptionalg, e.status
FROM   v$encrypted_tablespaces e
JOIN   v$tablespace t ON t.ts# = e.ts#
ORDER  BY t.name;

PROMPT
PROMPT === TDE-encrypted columns — DBA_ENCRYPTED_COLUMNS ===
COLUMN owner       FORMAT A20
COLUMN table_name  FORMAT A28
COLUMN column_name FORMAT A26
COLUMN encryption_alg FORMAT A16
SELECT owner, table_name, column_name, encryption_alg, salt
FROM   dba_encrypted_columns
ORDER  BY owner, table_name, column_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL wallet_status=' || NVL(MAX(status),'NONE') FROM v$encryption_wallet;
SELECT 'KEYVAL wallet_type=' || NVL(MAX(wallet_type),'NONE') FROM v$encryption_wallet;
SELECT 'KEYVAL wallet_open=' ||
       CASE WHEN EXISTS (SELECT 1 FROM v$encryption_wallet WHERE status IN ('OPEN','OPEN_NO_MASTER_KEY'))
            THEN 'YES' ELSE 'NO' END
FROM dual;
SELECT 'KEYVAL master_keys=' || TO_CHAR(COUNT(*)) FROM v$encryption_keys;
SELECT 'KEYVAL encrypted_tablespaces=' || TO_CHAR(COUNT(*)) FROM v$encrypted_tablespaces;
SELECT 'KEYVAL encrypted_columns=' || TO_CHAR(COUNT(*)) FROM dba_encrypted_columns;
SET HEADING ON

PROMPT === encryption_status.sql complete ===
