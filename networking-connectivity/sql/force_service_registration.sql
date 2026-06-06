-- TIER: T2 | REVERSIBLE | force immediate dynamic service (re)registration with listeners
-- Run via: connect_db networking svc-reg-force "@sql/force_service_registration.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn)
--
-- `ALTER SYSTEM REGISTER` tells PMON/LREG to register the instance's services with
-- its configured listeners NOW instead of waiting up to ~60s for the next cycle.
-- It is REVERSIBLE/benign: it only (re)publishes already-configured dynamic
-- registration; it does NOT change any parameter or persist anything, and a service
-- that is already registered is simply re-announced (idempotent no-op effect).
--
-- Used as the --execute action of the "dynamic service registration" task after a
-- listener restart or a local_listener change, to avoid the registration delay.
-- The connected user (dba_ai_conn) must have ALTER SYSTEM. Stable on 19c and 23ai.
--
-- NOTE: this only affects DYNAMIC registration. STATIC entries (listener.ora
-- SID_LIST) are not touched here; manage them with the host listener scripts.

SET FEEDBACK ON
WHENEVER SQLERROR EXIT 1

PROMPT === Before: registration-driving parameters ===
SET HEADING ON
SET LINESIZE 200
COLUMN name  FORMAT A20
COLUMN value FORMAT A120
SELECT name, value FROM v$parameter
WHERE  name IN ('service_names','local_listener','remote_listener')
ORDER  BY name;

PROMPT
PROMPT === Forcing dynamic re-registration: ALTER SYSTEM REGISTER ===
ALTER SYSTEM REGISTER;

PROMPT
PROMPT === ALTER SYSTEM REGISTER issued. ===
PROMPT Verify on the host with: lsnrctl status <listener_name>
PROMPT Services registered dynamically by PMON/LREG will appear with status
PROMPT READY/BLOCKED (not UNKNOWN). Re-running this is harmless (idempotent).
