-- TIER: T1 | OBSERVE | report expired / soon-to-expire accounts (read-only)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/expired_accounts.sh / .ps1 (report subcommand) via connect_db.
--
-- Read-only. Lists accounts whose password is EXPIRED, in the grace period, or due
-- to expire within &DAYS days. No DEFINE required for &DAYS -> defaults to 14.
--
-- Versions: dba_users.expiry_date + account_status stable on 19c & 23ai.

SET FEEDBACK OFF
SET PAGESIZE 200
SET LINESIZE 200
COLUMN username        FORMAT A30
COLUMN account_status  FORMAT A24
COLUMN expiry_date     FORMAT A20
COLUMN days_to_expiry  FORMAT 9999
COLUMN profile         FORMAT A20

-- CONTRACT: caller defines DAYS before running this file (the wrapper always passes
-- "DEFINE DAYS=<n>", default 14). A bare SQLcl MCP run should prefix:  DEFINE DAYS = 14
-- No in-file hardcode, so the caller's value always wins.
SET DEFINE ON

PROMPT == Accounts EXPIRED or expiring within &DAYS days (excludes Oracle-maintained) ==
SELECT username,
       account_status,
       TO_CHAR(expiry_date,'YYYY-MM-DD HH24:MI') AS expiry_date,
       CASE WHEN expiry_date IS NULL THEN NULL
            ELSE TRUNC(expiry_date - SYSDATE) END AS days_to_expiry,
       profile
FROM   dba_users
WHERE  NVL(oracle_maintained,'N') = 'N'
  AND  username NOT IN ('SYS','SYSTEM','SYSAUX','DBSNMP','XS$NULL')
  AND ( account_status LIKE 'EXPIRED%'
        OR (expiry_date IS NOT NULL AND expiry_date <= SYSDATE + &DAYS) )
ORDER BY expiry_date NULLS LAST, username;

PROMPT == Summary by account_status ==
SELECT account_status, COUNT(*) AS n
FROM   dba_users
WHERE  NVL(oracle_maintained,'N') = 'N'
GROUP  BY account_status
ORDER  BY account_status;
