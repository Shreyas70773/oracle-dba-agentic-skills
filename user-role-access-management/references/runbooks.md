# Oracle DBA - User, Role & Access Management: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / STRUCTURAL / SECURITY-ARCHITECTURE).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these changes. By design. The only
>   automation that ships for these topics is the **read-only** review wrappers
>   (`directory_integration_review.{sh,ps1}`, `access_review.{sh,ps1}`) for pre-flight and
>   verification.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - Intended workflow: **a human operator reads the runbook, completes the pre-flight
>   checklist, obtains an approval token, then runs the exact commands below by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant section** and **STOP** with exit code `EX_APPROVAL` (6) until a human supplies
> a valid token. Do not connect privileged, do not alter the auth model, do not drop.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step below
  explicitly says `AS SYSDBA`** (a few directory-registration and recovery-class steps
  genuinely need SYSDBA). When SYSDBA is required, the operator supplies that privileged
  connection **interactively** — it is never the default and never auto-executed.
- **Secrets**: Oracle Wallet / external password store only. **No plaintext passwords,
  bind strings, directory bind credentials, or wallet passwords in argv, env, files, or
  these runbooks.** Placeholders like `<PDB_NAME>`, `<AD_DN>` are values you substitute,
  not secrets. Directory/wallet credentials are created with `mkstore` / `orapki` /
  `ADMINISTER KEY MANAGEMENT` interactively by the operator.
- **Logging**: when an operator drives one of these procedures from a wrapper, log each
  significant event with `log_event user-role-access-management <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/user-role-access-management/user-role-access-management.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/user-role-access-management/user-role-access-management.log`
- **Approval gate (every section)**. Before any change, the operator must pass a real
  change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token user-role-access-management <task-id> \
    ".claude/skills/oracle-dba/user-role-access-management/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill user-role-access-management -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/user-role-access-management/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called out
  inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
2. [ ] **Right database / container**: triple-check `ORACLE_SID`/`ORACLE_HOME`, the CDB,
       and the **exact PDB** (`SHOW CON_NAME`). 23ai is CDB-only; pick CDB-root vs PDB scope.
3. [ ] **Capture current state for rollback**: snapshot the affected user/role/profile/
       proxy/directory config (queries in each section) so you can reverse the change.
4. [ ] **Data Guard awareness**: user/role/profile DDL and `GRANT`/`REVOKE` are **redo-
       logged** and replicate to physical standbys automatically — run on the **PRIMARY**
       only; never issue DDL on a mounted/read-only standby. Listener/`sqlnet.ora`/
       `ldap.ora`/wallet files are **host-local** and must be replicated to EACH standby
       host **by hand** (they are not shipped by redo).
5. [ ] **Least privilege**: confirm `dba_ai_conn` (or the interactive SYSDBA where stated)
       legitimately holds the authority for the change. Do not escalate beyond the ticket.
6. [ ] **Blast-radius review**: for any privileged grant, list who/what already holds it
       (`access_review.sh` / `privilege_review.sql`) and confirm the request is approved.
7. [ ] **Communication / window**: announce maintenance where an auth-model change can
       break existing logins (proxy/CMU/EUS cutovers especially).

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Proxy authentication setup | [`#proxy-auth`](#proxy-auth) | `ALTER USER ... GRANT CONNECT THROUGH` |
| 2 | Centrally Managed Users (CMU) / LDAP / AD | [`#cmu`](#cmu) | DB↔Active Directory via `dbca`/`mkstore`/global schema mapping |
| 3 | Enterprise User Security (EUS) | [`#eus`](#eus) | DB↔OID/OUD enterprise domains, roles, mappings |
| 4 | User account drop / deletion | [`#drop-user`](#drop-user) | `DROP USER ... CASCADE` |
| 5 | Privileged grant (escape hatch) | [`#privileged-grant`](#privileged-grant) | DBA-class grants the T2 scripts refuse |

---

<a id="proxy-auth"></a>
## 1. Proxy authentication setup — TIER 3

**Anchor:** `#proxy-auth` · **task-id:** `proxy-auth-setup`

### When it applies
Allow one database account (the **proxy**, often an app/middle-tier user) to connect
**through** to a **client/target** schema so end-user identity is preserved and the
client's own password is never shared. Implemented with `ALTER USER <client> GRANT
CONNECT THROUGH <proxy>`. This **changes the authentication trust model** — hence T3.
Proxy auth is also the foundation for connection pools that "become" different schemas.

### Pre-flight (plus universal list)
- [ ] Both the **proxy** and the **client** users already exist (create with
      `create_user.sh` / `create_schema.sh` first if not).
- [ ] Decide the **role policy** for the proxy session: ALL client roles, a NAMED subset,
      or NO roles (`WITH NO ROLES`). Least privilege: prefer a named subset.
- [ ] Decide the **authentication requirement**: `AUTHENTICATED USING PASSWORD` (proxy
      must present the client password — rare) vs the default (proxy presents its own
      credential). For wallet/middle-tier pools the default is normal.
- [ ] Discover current state (read-only):
      `scripts/directory_integration_review.sh proxy` (runs `sql/proxy_auth_review.sql`).
- [ ] Approval token. Gate: `require_approval_token ... proxy-auth-setup ...#proxy-auth`.

### Discover / verify the current trust (read-only, safe)
```sql
-- via dba_ai_conn (read-only). 19c & 23ai identical.
SELECT proxy, client, flags, authentication FROM proxy_users ORDER BY proxy, client;
SELECT client, proxy, authentication, flags FROM dba_proxies ORDER BY client, proxy;
-- confirm both accounts exist and their auth type:
SELECT username, account_status, authentication_type
  FROM dba_users WHERE username IN (UPPER('<PROXY>'), UPPER('<CLIENT>'));
```

### Execution (changes the auth model — token required)
> 19c and 23ai: **identical** `GRANT/REVOKE CONNECT THROUGH` syntax. `dba_ai_conn`
> needs the privilege to alter both accounts (typically `ALTER USER`, held out of band);
> SYSDBA is NOT required. Run on the **PRIMARY**; it replicates via redo.

```sql
-- A) Proxy may use ALL of the client's (default) roles — broadest; use sparingly:
ALTER USER <CLIENT> GRANT CONNECT THROUGH <PROXY>;

-- B) Least-privilege: proxy may activate ONLY a named role set during the proxy session:
ALTER USER <CLIENT> GRANT CONNECT THROUGH <PROXY> WITH ROLE <ROLE1>, <ROLE2>;

-- C) Proxy may activate NO roles (object grants only):
ALTER USER <CLIENT> GRANT CONNECT THROUGH <PROXY> WITH NO ROLES;

-- D) Require the proxy to present the CLIENT's password too (strongest, rarely used):
ALTER USER <CLIENT> GRANT CONNECT THROUGH <PROXY> AUTHENTICATED USING PASSWORD;
```

#### Multitenant note
Proxy relationships are **local to the container**. Set the correct PDB first:
```sql
ALTER SESSION SET CONTAINER = <PDB_NAME>;   -- then run the ALTER USER ... above
```
> **23ai delta:** schema-level privileges and read-only users may reduce how broadly a
> proxy needs roles; the `GRANT CONNECT THROUGH` form itself is unchanged. Note observed
> behaviour in `version-notes.md`.

### How a client then connects through the proxy (for app/test validation)
```text
-- SQLcl / sqlplus syntax: proxy[client]/<proxy-credential-from-wallet>@<service>
sql <PROXY>[<CLIENT>]@<service>          # client identity = <CLIENT>, authenticated as <PROXY>
```

### Verification
```sql
-- via dba_ai_conn (read-only)
SELECT proxy, client, flags FROM proxy_users
 WHERE proxy=UPPER('<PROXY>') AND client=UPPER('<CLIENT>');     -- expect 1 row
SELECT client, proxy, authentication, flags FROM dba_proxies
 WHERE proxy=UPPER('<PROXY>') AND client=UPPER('<CLIENT>');
-- After a real proxy connect, confirm the session identity split:
-- SELECT SYS_CONTEXT('USERENV','PROXY_USER'), SYS_CONTEXT('USERENV','SESSION_USER') FROM dual;
```
- [ ] App / pool can connect through the proxy and lands in the client schema with the
      intended (named) roles only.
- [ ] `log_event user-role-access-management proxy-auth-setup T3 false ok proxy=<PROXY> client=<CLIENT> ...`.

### Rollback / abort guidance
- **Reverse is exact and online:** `ALTER USER <CLIENT> REVOKE CONNECT THROUGH <PROXY>;`
  removes the relationship; existing proxy sessions end on disconnect.
- If you granted too-broad roles, re-issue the `GRANT CONNECT THROUGH ... WITH ROLE ...`
  with the narrower set (it replaces the prior role policy) — no drop needed.
- Nothing here drops or alters the underlying accounts, so aborting before/after is safe;
  if a connection pool was reconfigured to use the proxy, point it back first.

---

<a id="cmu"></a>
## 2. Centrally Managed Users (CMU) / LDAP / Active Directory — TIER 3

**Anchor:** `#cmu` · **task-id:** `cmu-setup`

### When it applies
Integrate the database directly with **Microsoft Active Directory** (or generic LDAP) so
AD users/groups authenticate and authorise against the DB as **global users/roles** — no
separate Oracle directory (OID/OUD) required. CMU is Oracle's strategic centralised-user
model (18c+). Setup touches `sqlnet.ora`/`ldap.ora`, a DB-to-AD wallet, the
`LDAP_DIRECTORY_ACCESS` parameter, and `CREATE USER ... IDENTIFIED GLOBALLY AS '<AD-DN>'`
mappings — a **security-architecture change**, hence T3.

### Pre-flight (plus universal list)
- [ ] AD reachable from the DB host; an AD service account with read access for CMU is
      provisioned by the AD team; the AD schema extension (for password auth) is decided.
- [ ] Choose the auth method: **password-based CMU** (AD verifies the password; needs the
      AD schema extension + the `orclCommonAttribute`) or **Kerberos / PKI** (no schema
      extension). Most on-prem deployments use password CMU.
- [ ] **TLS to AD**: a wallet with AD's CA cert is required (LDAPS). Plan `orapki`/`mkstore`
      steps. Wallet password supplied interactively; never stored in these files.
- [ ] **Per-host**: `sqlnet.ora`, `ldap.ora`, and the DB-to-AD wallet are **host-local**.
      On Data Guard you must replicate them to **every** primary/standby host by hand.
- [ ] Discover current state: `scripts/directory_integration_review.sh cmu`
      (runs `sql/centrally_managed_users_review.sql`).
- [ ] Approval token. Gate: `require_approval_token ... cmu-setup ...#cmu`.

### Step 1 — Network / directory files on the DB host (OS, interactive)
```text
# $ORACLE_HOME/network/admin/ldap.ora  (point at AD; LDAPS port 636)
DIRECTORY_SERVERS=(adhost1.example.com:636:636, adhost2.example.com:636:636)
DIRECTORY_SERVER_TYPE=AD

# $ORACLE_HOME/network/admin/sqlnet.ora  (wallet that trusts AD's CA + holds the DB-AD cred)
WALLET_LOCATION=(SOURCE=(METHOD=FILE)(METHOD_DATA=(DIRECTORY=/etc/oracle/wallets/cmu)))   # Windows: C:\oracle\wallets\cmu
LDAP_DIRECTORY_ACCESS=PASSWORD     # or NO/SSL per method; PASSWORD = AD verifies the pw
```

### Step 2 — Create the DB-to-AD wallet (OS, interactive; secrets stay in the wallet)
```text
# Create an auto-login wallet and add AD's CA cert + the DB connection user credential.
orapki wallet create -wallet /etc/oracle/wallets/cmu -auto_login            # prompts for wallet pw
orapki wallet add    -wallet /etc/oracle/wallets/cmu -trusted_cert -cert /path/AD_CA.cer
# Store the AD lookup credential in the wallet (NOT in any file/argv):
mkstore -wrl /etc/oracle/wallets/cmu -createEntry ORACLE.SECURITY.DN '<cmu-bind-DN>'
mkstore -wrl /etc/oracle/wallets/cmu -createEntry ORACLE.SECURITY.PASSWORD       # prompts; never echoed
```

### Step 3 — Set the DB parameter (SQL; AS SYSDBA interactive, CDB/PDB scope)
```sql
-- AS SYSDBA (interactive). 19c & 23ai identical. In a CDB set per-PDB or at root as policy.
ALTER SYSTEM SET LDAP_DIRECTORY_ACCESS = 'PASSWORD' SCOPE=BOTH;     -- matches sqlnet.ora
-- (re-read of ldap.ora/wallet is dynamic; a listener/instance bounce is NOT normally needed)
```

### Step 4 — Map AD identities to DB global users/roles (SQL via dba_ai_conn or SYSDBA)
```sql
-- Exclusive mapping: one DB schema per AD user (DN). 19c & 23ai identical.
CREATE USER <DBUSER> IDENTIFIED GLOBALLY AS 'CN=<ad-user>,OU=Users,DC=example,DC=com'
  DEFAULT TABLESPACE USERS TEMPORARY TABLESPACE TEMP;
GRANT CREATE SESSION TO <DBUSER>;

-- Shared mapping: many AD users (an AD GROUP) share ONE DB schema + a global role.
CREATE USER <SHARED_SCHEMA> IDENTIFIED GLOBALLY AS '';     -- empty DN = shared/global
CREATE ROLE <GLOBAL_ROLE> IDENTIFIED GLOBALLY;
-- Map the AD GROUP DN to the shared schema + role:
ALTER USER <SHARED_SCHEMA> GRANT CONNECT THROUGH ENTERPRISE USERS;   -- (where applicable)
-- (the AD group -> shared schema/role mapping is completed per Oracle CMU docs for your method)
GRANT <GLOBAL_ROLE> TO <SHARED_SCHEMA>;
```
> **23ai delta:** CMU is the recommended centralised model; 23ai broadens supported AD
> topologies and tightens defaults. The `IDENTIFIED GLOBALLY` DDL is unchanged. Confirm
> the exact group-mapping object names for your release and record in `version-notes.md`.

### Verification
```sql
-- via dba_ai_conn (read-only); or directory_integration_review.sh cmu
SELECT name, value FROM v$parameter WHERE name='ldap_directory_access';     -- PASSWORD/SSL
SELECT username, account_status, authentication_type FROM dba_users
 WHERE authentication_type='GLOBAL' ORDER BY username;                       -- mapped users
SELECT role, authentication_type FROM dba_roles WHERE authentication_type='GLOBAL';
```
- [ ] An AD user can log in to the DB with their AD credential and lands in the mapped
      schema with the mapped (global) roles.
- [ ] `log_event user-role-access-management cmu-setup T3 false ok ...`.

### Rollback / abort guidance
- **Reverse order**: drop the global users/roles you created
  (`DROP USER <DBUSER>;` / `DROP ROLE <GLOBAL_ROLE>;`), then set
  `ALTER SYSTEM SET LDAP_DIRECTORY_ACCESS='NONE' SCOPE=BOTH;`, then remove the `ldap.ora`
  / `sqlnet.ora` `WALLET_LOCATION` lines and the CMU wallet — on **every** host.
- Local (password / external / wallet) accounts are unaffected by CMU and keep working,
  so a partial CMU rollback never locks out existing local DBAs (keep at least one local
  privileged account as a break-glass — verify before cutover).
- If AD is unreachable after enabling CMU, global logins fail but local logins still work;
  set `LDAP_DIRECTORY_ACCESS='NONE'` to fall back while you fix connectivity.

---

<a id="eus"></a>
## 3. Enterprise User Security (EUS) — TIER 3

**Anchor:** `#eus` · **task-id:** `eus-setup`

### When it applies
Centralise users/roles via **Oracle Internet Directory (OID)** or **Oracle Unified
Directory (OUD)** — the classic enterprise-directory model. Use EUS when you already run
OID/OUD enterprise domains; for **new** deployments Oracle steers you to **CMU** (§2).
Setup registers the DB with the directory (a wallet + DSI), creates enterprise domains,
enterprise roles, and maps them to global DB schemas/roles — a security-architecture
change, hence T3.

### Pre-flight (plus universal list)
- [ ] OID/OUD reachable; an enterprise domain exists (or will be created) in the directory.
- [ ] A **DB registration wallet** (`dbca -configureDatabase`/`netca`/`DBCA EUS` or
      `Database Configuration Assistant` EUS option) is planned; wallet pw interactive.
- [ ] **Per-host** `ldap.ora`, `sqlnet.ora` (`WALLET_LOCATION`), and the registration
      wallet are host-local — replicate to **every** DG host by hand.
- [ ] Keep at least one **local** privileged break-glass account (verify it works first).
- [ ] Discover current state: `scripts/directory_integration_review.sh eus`
      (runs `sql/enterprise_user_security_review.sql`).
- [ ] Approval token. Gate: `require_approval_token ... eus-setup ...#eus`.

### Step 1 — Register the DB with the directory (OS/tooling, interactive)
```text
# ldap.ora points at OID/OUD; sqlnet.ora WALLET_LOCATION points at the registration wallet.
# Register with the EUS-enabled DBCA option (interactive), which:
#   - creates the DB registration entry + wallet (DSI),
#   - sets LDAP_DIRECTORY_ACCESS appropriately.
dbca   # -> "Configure Database Options" -> register with the directory (OID/OUD)
# (or the equivalent Enterprise Manager / DBCA silent response file)
```

### Step 2 — Directory side: enterprise domain, enterprise role, mappings (directory tooling)
```text
# In OID/OUD (eusm / Enterprise Manager / OUD tooling), interactively:
#   - add the DB to an ENTERPRISE DOMAIN,
#   - create an ENTERPRISE ROLE in that domain,
#   - map the enterprise role -> a GLOBAL DB role (created in Step 3),
#   - map enterprise users/groups -> a shared global schema (created in Step 3).
eusm createRole enterprise_role="AppReader" domain_name="<DomainName>" realm_dn="<realm>"
eusm addGlobalRole enterprise_role="AppReader" domain_name="<DomainName>" \
     dbConnectString="<service>" dbUser="-" dbUserPassword="-" \
     dbGlobalRole="<GLOBAL_ROLE>"     # credentials resolved interactively / from wallet
```

### Step 3 — DB side: global schema + global roles (SQL via dba_ai_conn or SYSDBA)
```sql
-- 19c & 23ai identical DDL.
-- Shared schema that enterprise users map into:
CREATE USER <SHARED_SCHEMA> IDENTIFIED GLOBALLY AS '';
GRANT CREATE SESSION TO <SHARED_SCHEMA>;
-- Global role that the enterprise role maps to (granted only via the directory):
CREATE ROLE <GLOBAL_ROLE> IDENTIFIED GLOBALLY;
-- Grant object/role privileges INTO the global role as the app needs:
GRANT SELECT ON <OWNER>.<TABLE> TO <GLOBAL_ROLE>;
```
> **23ai delta:** EUS remains **supported** for existing OID/OUD estates; new builds
> should prefer CMU (§2). DDL above is unchanged across 19c/23ai. Record any directory-
> tooling differences in `version-notes.md`.

### Verification
```sql
-- via dba_ai_conn (read-only); or directory_integration_review.sh eus
SELECT name, value FROM v$parameter
 WHERE name IN ('ldap_directory_access','ldap_directory_sysauth');
SELECT username, account_status, external_name FROM dba_users
 WHERE authentication_type='GLOBAL' ORDER BY username;
SELECT role, authentication_type FROM dba_roles WHERE authentication_type='GLOBAL';
```
- [ ] An enterprise user authenticates via OID/OUD, maps into the shared schema, and the
      enterprise role activates the mapped global role.
- [ ] `log_event user-role-access-management eus-setup T3 false ok ...`.

### Rollback / abort guidance
- **Reverse order**: in the directory remove the user/role mappings and the DB from the
  enterprise domain; on the DB drop the global schema/roles; unregister the DB from the
  directory; remove `ldap.ora`/`sqlnet.ora` directory lines + registration wallet on every
  host; set `LDAP_DIRECTORY_ACCESS='NONE'`.
- Local privileged accounts keep working throughout — confirm the break-glass account
  before cutover so a directory outage never locks you out.
- If the directory is unreachable, enterprise logins fail but local logins still work;
  fall back to `LDAP_DIRECTORY_ACCESS='NONE'` while you restore connectivity.

---

<a id="drop-user"></a>
## 4. User account drop / deletion — TIER 3

**Anchor:** `#drop-user` · **task-id:** `drop-user`

### When it applies
Permanently remove a database account. `DROP USER <u> CASCADE` **drops the user AND every
object it owns** (tables, data, code, grants) — irreversible without a restore. Account
creation is T2 (`create_user.sh`); deletion is T3 because of the blast radius. Strongly
prefer **LOCK + EXPIRE** (reversible, via `lock_unlock_account.sh` / `reset_password.sh`)
during a deprovisioning grace period, and only `DROP` after the grace window with sign-off.

### Pre-flight (plus universal list)
- [ ] Confirm the account is truly decommissioned and the **grace/lock period elapsed**.
      Default deprovisioning: `lock_unlock_account.sh --user <U> --action lock --execute`
      then drop later — not an immediate drop.
- [ ] **Inventory what will be lost** (objects, sessions, dependencies) — queries below.
- [ ] **Take a logical export FIRST** (object recovery path) — see the Backup & Recovery
      skill's `datapump_export` for a schema export of `<U>` before dropping.
- [ ] Kill / confirm no **active sessions** for the user (drop fails if connected).
- [ ] **Not Oracle-maintained**: never drop SYS/SYSTEM/SYSAUX/DBSNMP or any
      `ORACLE_MAINTAINED='Y'` account. The query below asserts this.
- [ ] Approval token. Gate: `require_approval_token ... drop-user ...#drop-user`.

### Inventory the blast radius (read-only, safe)
```sql
-- via dba_ai_conn (read-only). 19c & 23ai identical.
SELECT username, account_status, oracle_maintained, created, last_login
  FROM dba_users WHERE username=UPPER('<U>');                         -- must be oracle_maintained='N'
SELECT object_type, COUNT(*) FROM dba_objects WHERE owner=UPPER('<U>')
 GROUP BY object_type ORDER BY object_type;                           -- what CASCADE will drop
SELECT SUM(bytes)/1024/1024 AS mb FROM dba_segments WHERE owner=UPPER('<U>');
SELECT sid, serial#, status, machine, program FROM v$session
 WHERE username=UPPER('<U>');                                         -- active sessions (must clear)
SELECT grantee, privilege FROM dba_tab_privs WHERE owner=UPPER('<U>'); -- who depends on its objects
```

### Execution (IRREVERSIBLE — token required)
> 19c and 23ai: identical. Set the correct PDB first (`ALTER SESSION SET CONTAINER=<PDB>`).
> `dba_ai_conn` needs `DROP USER`; this is a privileged step — confirm authority.

```sql
-- 1) (Reversible deprovisioning, STRONGLY preferred first): lock + expire, keep for grace.
ALTER USER <U> ACCOUNT LOCK;
ALTER USER <U> PASSWORD EXPIRE;

-- 2) Clear any remaining sessions (run per row from the v$session query above):
-- ALTER SYSTEM KILL SESSION '<sid>,<serial#>' IMMEDIATE;

-- 3) FINAL, irreversible drop (after grace + export + sign-off):
DROP USER <U> CASCADE;            -- drops the user and ALL its objects/data
```

### Verification
```sql
SELECT COUNT(*) FROM dba_users   WHERE username=UPPER('<U>');     -- expect 0
SELECT COUNT(*) FROM dba_objects WHERE owner   =UPPER('<U>');     -- expect 0
```
- [ ] Dependent objects/synonyms/views in OTHER schemas re-pointed or accepted as invalid.
- [ ] `log_event user-role-access-management drop-user T3 false ok user=<U> ...`.

### Rollback / abort guidance
- **There is no undo for `DROP USER ... CASCADE`.** Recovery = re-create the user
  (`create_user.sh`) and **Data Pump import** the pre-drop export, or perform a Tier-3
  recovery (PITR / table recovery) from the **Backup & Recovery** skill's runbooks.
- This is exactly why deprovisioning defaults to **LOCK + EXPIRE** (reversible) and the
  drop is gated, late, and preceded by an export. If in doubt, **do not drop** — leave the
  account locked.
- If the drop errors on active sessions, do **not** force; clear sessions and retry.

---

<a id="privileged-grant"></a>
## 5. Privileged grant (escape hatch) — TIER 3

**Anchor:** `#privileged-grant` · **task-id:** `privileged-grant`

### When it applies
The T2 self-service paths (`grant_access.sh`, `create_role.sh`, and the SQL behind them)
deliberately **REFUSE** DBA-class grants and route here. This covers granting any of:
`DBA`, `ALL PRIVILEGES`, `SYSDBA`/`SYSOPER`/`SYSBACKUP`/`SYSDG`/`SYSKM`/`SYSRAC`,
`PDB_DBA`, `GRANT ANY PRIVILEGE`/`ROLE`/`OBJECT PRIVILEGE`, `BECOME USER`,
`ALTER SYSTEM`/`ALTER DATABASE`, `CREATE/ALTER/DROP USER`, `AUDIT SYSTEM`,
`EXEMPT ACCESS POLICY`, and similar — or packaging them into a role. These confer
control-plane power; they are never auto-granted.

### Pre-flight (plus universal list)
- [ ] **Named approver + ticket**: privileged access must be individually approved, time-
      boxed where possible, and recorded. Record WHO requested, WHO approved, WHY, and an
      expiry/review date.
- [ ] **Current holders**: list who already has the privilege/role so you understand the
      delta (`access_review.sh`, `privilege_review.sql`).
- [ ] **SYSDBA/SYSOPER specifically**: administrative privileges are granted via the
      **password file** (`orapwd` / `V$PWFILE_USERS`), not plain `GRANT`, and replicate to
      standbys via the password file — handle deliberately.
- [ ] Prefer granting a **role** (revocable, auditable) over a direct system privilege, and
      prefer **time-boxed** grants you will revoke on the review date.
- [ ] Approval token. Gate: `require_approval_token ... privileged-grant ...#privileged-grant`.

### Discover current holders (read-only, safe)
```sql
-- via dba_ai_conn (read-only). 19c & 23ai identical.
SELECT grantee, granted_role, admin_option FROM dba_role_privs
 WHERE granted_role IN ('DBA','PDB_DBA','CDB_DBA') ORDER BY grantee;
SELECT grantee, privilege, admin_option FROM dba_sys_privs
 WHERE privilege LIKE '%ANY%' OR privilege IN
   ('ALTER SYSTEM','ALTER DATABASE','BECOME USER','CREATE USER','ALTER USER','DROP USER',
    'GRANT ANY PRIVILEGE','GRANT ANY ROLE','EXEMPT ACCESS POLICY')
 ORDER BY grantee, privilege;
SELECT * FROM v$pwfile_users;     -- SYSDBA/SYSOPER/SYS* holders (password-file based)
```

### Execution (control-plane power — token required; run by a human)
> 19c and 23ai: identical GRANT syntax. Set the correct PDB first. SYSDBA/SYS* go via the
> password file, NOT a plain GRANT.
```sql
-- Privileged ROLE grant (revocable, auditable — preferred form):
GRANT DBA TO <GRANTEE>;                       -- or PDB_DBA within a PDB
-- Privileged SYSTEM privilege (use the narrowest that satisfies the need):
GRANT SELECT ANY TABLE TO <GRANTEE>;          -- example; avoid GRANT ANY PRIVILEGE
-- Administrative privilege (password file; AS SYSDBA, interactive):
-- GRANT SYSDBA TO <GRANTEE>;                  -- adds to V$PWFILE_USERS; handle deliberately
```
> Packaging into a role: create the role with `create_role.sh` for the LOW-risk members,
> then add the privileged member here under the ticket (the script blocklist will not do
> it for you). Keep privileged roles small and named.

### Verification
```sql
SELECT grantee, granted_role, admin_option FROM dba_role_privs
 WHERE grantee=UPPER('<GRANTEE>') AND granted_role IN ('DBA','PDB_DBA','CDB_DBA');
SELECT grantee, privilege FROM dba_sys_privs WHERE grantee=UPPER('<GRANTEE>');
SELECT * FROM v$pwfile_users WHERE username=UPPER('<GRANTEE>');   -- for SYS* grants
```
- [ ] Grant matches exactly what the ticket approved (no extra privileges crept in).
- [ ] Review/expiry date recorded; a revoke task is scheduled if time-boxed.
- [ ] `log_event user-role-access-management privileged-grant T3 false ok grantee=<GRANTEE> ...`.

### Rollback / abort guidance
- **Reverse is exact**: `REVOKE <PRIV|ROLE> FROM <GRANTEE>;` (and for SYS* remove from the
  password file: `REVOKE SYSDBA FROM <GRANTEE>;`). Revocation is online; in-flight sessions
  keep already-acquired privileges until they reconnect — bounce the session if immediate
  removal is required.
- If a grant was broader than approved, revoke and re-grant the narrowest equivalent.
- Never leave a time-boxed privileged grant un-revoked past its review date — schedule the
  revoke when you grant.

---

## Cross-references & escalation

- **Self-service T1/T2 tasks** — user create/lock/unlock/expire, schema/role create,
  standard (low-risk) grants, profiles, password verify function, and all read-only
  reviews — live in this skill's `scripts/` and `sql/` (auto-executable: T1 read-only;
  T2 with `--dry-run` default). Keep those green; they are the inputs/verification for
  these runbooks.
- **Drop/decommission of whole schemas + objects** beyond a single user belongs to the
  **Decommissioning & Lifecycle** domain — cross-reference; do not improvise mass drops.
- **TDE / network encryption / Database Vault / auditing** are the **Security, Encryption
  & Auditing** skill — directory wallets here are for CMU/EUS auth only, not TDE keystores.
- **Object-level recovery after a bad drop** is the **Backup & Recovery** skill
  (`#table-recover` / `#pitr`).
- **Version deltas (19c vs 23ai)** are consolidated in `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is asked to "just create the proxy / enable CMU / drop the user / grant DBA",
  the correct response is to print the relevant section, log `outcome=blocked code=6`, and
  wait for a human with a token.
