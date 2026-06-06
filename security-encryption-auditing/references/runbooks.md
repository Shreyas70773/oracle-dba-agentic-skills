# Oracle DBA - Security, Encryption & Auditing: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (security/encryption architecture build-out,
> CVE patch APPLY, or structural privilege/audit change).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these operations. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell).
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands below
>   by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not encrypt, do not rotate keys,
> do not patch, do not revoke.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step below
  explicitly says `AS SYSDBA` or `AS SYSKM`** (TDE keystore management genuinely needs
  `SYSKM`; some structural steps need `SYSDBA` for `ALTER SYSTEM`/`STARTUP`). When a
  privileged role is required, the operator supplies that connection **interactively**
  — it is never the default and never auto-executed.
- **Keystore / TDE / network secrets**: Oracle Wallet / external password store only.
  **NEVER** put a keystore password, key material, certificate password, or DV account
  password in argv, env, a file, a log, or this runbook. Where a step needs a keystore
  password, type it **interactively** (`IDENTIFIED BY "<typed-at-prompt>"`); the value
  shown as `"<keystore_pwd>"` is a prompt placeholder you replace by hand.
- **Logging**: when an operator drives a procedure from a wrapper, log each significant
  event with `log_event security <task> T3 false <outcome> ...`. Canonical paths:
  - Linux:   `/var/log/oracle-dba/security/security.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/security/security.log`
- **Approval gate (every section)**. Before any structural step, the operator must pass
  a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token security <task-id> \
    ".claude/skills/oracle-dba/security-encryption-auditing/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill security -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/security-encryption-auditing/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, EE,
  single-instance **and** Data Guard, on-prem. Per-version deltas are called out inline
  and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with stakeholders.
2. [ ] **Fresh backup** (RMAN + spfile/pfile, and for TDE the **keystore files**)
       confirmed valid and restorable. Encryption changes without a keystore backup are
       a data-loss risk — a lost master key = unrecoverable encrypted data.
3. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB` / PDB /
       host. Run `scripts/checks/encryption_status_check.*`, `audit_report.*`, or
       `security_baseline_check.*` first to capture the BEFORE state.
4. [ ] **Data Guard awareness**: a TDE master key, keystore, or DV/redaction/VPD change
       on the primary must be propagated/valid on every standby. Coordinate with the
       HA/Data Guard skill before role transitions.
5. [ ] **Multitenant scope**: decide CDB root vs PDB. 23ai is CDB-only (non-CDB
       desupported). Keystore mode (united vs isolated) and policy scope differ by container.
6. [ ] **License check**: Advanced Security Option (TDE beyond basic, Data Redaction)
       and Database Vault are separately licensed. Confirm entitlement before enabling.
7. [ ] **Rollback plan open** in front of you (each section has one). Know how to abort.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Transparent Data Encryption (TDE) setup | [`#tde-setup`](#tde-setup) | keystore + master key + encrypt tablespace |
| 2 | Wallet / keystore management | [`#wallet-mgmt`](#wallet-mgmt) | create/open/close/auto-login/merge/migrate |
| 3 | TDE key rotation | [`#key-rotation`](#key-rotation) | `SET KEY` master-key rekey |
| 4 | Network encryption (TLS / native) setup | [`#net-encryption`](#net-encryption) | sqlnet.ora native + TCPS |
| 5 | Data Redaction configuration | [`#data-redaction`](#data-redaction) | `DBMS_REDACT` policies |
| 6 | Virtual Private Database (VPD) setup | [`#vpd`](#vpd) | `DBMS_RLS` row-level security |
| 7 | Database Vault configuration | [`#database-vault`](#database-vault) | `DVSYS` realms / command rules |
| 8 | Audit Vault & Database Firewall (AVDF) | [`#avdf`](#avdf) | appliance + agent |
| 9 | Security CVE patch apply | [`#cve-patch`](#cve-patch) | OPatch + datapatch |
| 10 | Unified Audit — create custom policy | [`#unified-audit`](#unified-audit) | `CREATE AUDIT POLICY` |
| 11 | Privilege analysis — REVOKE unused | [`#priv-analysis`](#priv-analysis) | least-privilege revoke |
| 12 | Deep sensitive-data discovery (TSDP / Data Safe) | [`#tsdp`](#tsdp) | content-based discovery |

---

<a id="tde-setup"></a>
## 1. Transparent Data Encryption (TDE) setup — TIER 3

**Anchor:** `#tde-setup` · **task-id:** `tde-setup`

### When it applies
First-time enabling of TDE on a database: configure the keystore location, create and
open a software keystore, set the TDE master encryption key, create the auto-login
keystore, then encrypt tablespaces (and/or columns).

### Pre-flight (in addition to the universal checklist)
- [ ] RMAN backup valid; you can restore the whole DB. (Encryption is forward-only.)
- [ ] OS filesystem chosen for the keystore exists, is on local secure storage, backed
      up separately, and is NOT world-readable.
- [ ] `scripts/checks/encryption_status_check.*` shows the current posture (likely no
      keystore yet).
- [ ] On Data Guard: plan to copy the keystore to every standby and keep keys in sync.

### Diagnostics / current state
```sql
-- via dba_ai_conn (read-only)
SELECT * FROM v$encryption_wallet;
SHOW PARAMETER wallet_root
SHOW PARAMETER tde_configuration
SELECT name, value FROM v$parameter WHERE name IN ('wallet_root','tde_configuration');
```

### Procedure — 23ai (and 19c with WALLET_ROOT; preferred)
Use `WALLET_ROOT` + `TDE_CONFIGURATION` (recommended on 19c, standard on 23ai).

```sql
-- 1) Set keystore location (static; requires restart). AS SYSDBA, interactive.
ALTER SYSTEM SET WALLET_ROOT='/etc/oracle/wallets/$ORACLE_SID' SCOPE=SPFILE;
-- restart the instance so WALLET_ROOT takes effect (host op; SHUTDOWN/STARTUP).
ALTER SYSTEM SET TDE_CONFIGURATION="KEYSTORE_CONFIGURATION=FILE" SCOPE=BOTH;

-- 2) Create the software keystore under WALLET_ROOT/tde. AS SYSKM, interactive.
ADMINISTER KEY MANAGEMENT CREATE KEYSTORE IDENTIFIED BY "<keystore_pwd>";

-- 3) Open the keystore. In a CDB, CONTAINER=ALL opens root + open PDBs.
ADMINISTER KEY MANAGEMENT SET KEYSTORE OPEN
  IDENTIFIED BY "<keystore_pwd>" CONTAINER=ALL;

-- 4) Set the TDE master key (first key). CONTAINER=ALL for CDB-wide.
ADMINISTER KEY MANAGEMENT SET KEY
  IDENTIFIED BY "<keystore_pwd>" WITH BACKUP USING 'tde_first_key' CONTAINER=ALL;

-- 5) Create the auto-login (or local-auto-login) keystore so the DB opens the
--    keystore automatically at startup without a password prompt.
ADMINISTER KEY MANAGEMENT CREATE AUTO_LOGIN KEYSTORE
  FROM KEYSTORE IDENTIFIED BY "<keystore_pwd>";
```

### Procedure — 19c legacy (sqlnet.ora ENCRYPTION_WALLET_LOCATION)
Only if WALLET_ROOT is not adopted. Edit `$ORACLE_HOME/network/admin/sqlnet.ora`:
```
ENCRYPTION_WALLET_LOCATION =
 (SOURCE=(METHOD=FILE)(METHOD_DATA=(DIRECTORY=/etc/oracle/wallets/$ORACLE_SID)))
```
Then the same `ADMINISTER KEY MANAGEMENT CREATE KEYSTORE / SET KEYSTORE OPEN / SET KEY /
CREATE AUTO_LOGIN KEYSTORE` commands as above (no `WALLET_ROOT`/`TDE_CONFIGURATION`).

### Encrypt data
```sql
-- New encrypted tablespace (AES256 default in 19c+/23ai):
CREATE TABLESPACE app_enc DATAFILE '...' SIZE 1G ENCRYPTION USING 'AES256' DEFAULT STORAGE(ENCRYPT);

-- Online-encrypt an existing tablespace (12.2+ / 23ai), no downtime:
ALTER TABLESPACE users ENCRYPTION ONLINE USING 'AES256' ENCRYPT;

-- Column encryption (alternative to TS encryption):
ALTER TABLE hr.employees MODIFY (ssn ENCRYPT USING 'AES256');
```

### Verification
```sql
SELECT status, wallet_type FROM v$encryption_wallet;          -- expect OPEN / AUTOLOGIN
SELECT COUNT(*) FROM v$encryption_keys;                        -- >= 1 master key
SELECT t.name, e.encryptionalg, e.status
  FROM v$encrypted_tablespaces e JOIN v$tablespace t ON t.ts#=e.ts#;
```
Then re-run `scripts/checks/encryption_status_check.*` — `wallet_open=YES`, `master_keys>=1`.

### Rollback / abort
- Before SET KEY: drop the keystore files and unset `WALLET_ROOT` (restart) — clean abort.
- After SET KEY but before encrypting data: keystore can be closed; no data is encrypted yet.
- After encrypting a tablespace: decrypt online `ALTER TABLESPACE app_enc ENCRYPTION ONLINE
  DECRYPT;` (23ai/19c online) — but the master key must remain available. **Never delete
  the keystore while encrypted data exists** — that is permanent data loss.

### Data Guard note
Copy the keystore to every standby (same `WALLET_ROOT/tde` path) and open it there before
the standby applies redo for encrypted data. Master-key changes propagate via redo, but
the keystore file itself must exist on each node.

---

<a id="wallet-mgmt"></a>
## 2. Wallet / keystore management — TIER 3

**Anchor:** `#wallet-mgmt` · **task-id:** `wallet-mgmt`

### When it applies
Open/close the keystore, change the keystore password, add/convert auto-login, merge
keystores, or migrate a software keystore to Oracle Key Vault (OKV) / HSM.

### Diagnostics
```sql
SELECT wrl_type, status, wallet_type, wrl_parameter FROM v$encryption_wallet;
```
Common states: `CLOSED` (must OPEN before accessing encrypted data — ORA-28365),
`OPEN` (password keystore open), `AUTOLOGIN`/`LOCAL_AUTOLOGIN` (opens automatically).

### Procedure (19c & 23ai — identical DDL)
```sql
-- OPEN a password keystore (idempotent: already-open -> ORA-28354, harmless):
ADMINISTER KEY MANAGEMENT SET KEYSTORE OPEN IDENTIFIED BY "<keystore_pwd>" CONTAINER=ALL;

-- CLOSE (encrypted data becomes inaccessible until reopened):
ADMINISTER KEY MANAGEMENT SET KEYSTORE CLOSE IDENTIFIED BY "<keystore_pwd>" CONTAINER=ALL;

-- Change the keystore password:
ADMINISTER KEY MANAGEMENT ALTER KEYSTORE PASSWORD
  IDENTIFIED BY "<old_pwd>" SET "<new_pwd>" WITH BACKUP USING 'pre_pwd_change';

-- Add / refresh AUTO_LOGIN (so startup needs no password):
ADMINISTER KEY MANAGEMENT CREATE AUTO_LOGIN KEYSTORE FROM KEYSTORE
  IDENTIFIED BY "<keystore_pwd>";

-- Merge two software keystores (e.g. consolidating after migration):
ADMINISTER KEY MANAGEMENT MERGE KEYSTORE '/path/ks1' IDENTIFIED BY "<ks1_pwd>"
  INTO EXISTING KEYSTORE '/path/ks2' IDENTIFIED BY "<ks2_pwd>" WITH BACKUP;

-- Migrate software keystore -> OKV/HSM (HSM_PASSWORD typed interactively):
ADMINISTER KEY MANAGEMENT SET ENCRYPTION KEY IDENTIFIED BY "<hsm_pwd>"
  MIGRATE USING "<software_keystore_pwd>" WITH BACKUP;
```

### Verification
`SELECT status, wallet_type FROM v$encryption_wallet;` reflects the new state; re-run
`encryption_status_check.*`.

### Rollback / abort
- `OPEN`/`CLOSE` are inverses. A password change is reversed with another ALTER PASSWORD
  (you kept the `WITH BACKUP` copy). **Always keep the pre-change `WITH BACKUP` keystore
  copy** — it is your only rollback for a botched merge/migrate.

---

<a id="key-rotation"></a>
## 3. TDE key rotation — TIER 3

**Anchor:** `#key-rotation` · **task-id:** `key-rotation`

### When it applies
Periodic master-key rotation (compliance), or after a suspected key compromise. Rotation
creates a NEW master key and re-encrypts the per-tablespace/per-column keys with it;
existing data is NOT re-encrypted block-by-block (fast).

### Pre-flight
- [ ] Keystore is OPEN (password keystore) — rotation needs the keystore password.
- [ ] **Backup the keystore first** (`WITH BACKUP` does this inline).
- [ ] Data Guard: the new key reaches standbys via redo, but verify standby keystore is present.

### Procedure (19c & 23ai — identical)
```sql
-- Confirm open + capture current key id:
SELECT status FROM v$encryption_wallet;
SELECT key_id, activation_time FROM v$encryption_keys ORDER BY creation_time DESC FETCH FIRST 3 ROWS ONLY;

-- Rotate the master key (creates a new key, takes a keystore backup):
ADMINISTER KEY MANAGEMENT SET KEY
  IDENTIFIED BY "<keystore_pwd>" WITH BACKUP USING 'rotate_<yyyymmdd>' CONTAINER=ALL;
```

### Verification
```sql
SELECT key_id, TO_CHAR(activation_time,'YYYY-MM-DD HH24:MI') act
  FROM v$encryption_keys ORDER BY activation_time DESC FETCH FIRST 3 ROWS ONLY;
-- newest key_id should be active and newer than the prior one.
```
Re-run `encryption_status_check.*` — `master_keys` increased by 1.

### Rollback / abort
A rotation is forward-only — you cannot "un-rotate". The previous master key remains in
the keystore (so old backups still open). To revert operationally, rotate again to a key
you control. **Never** delete old keys from the keystore while any backup encrypted with
them might be restored.

---

<a id="net-encryption"></a>
## 4. Network encryption (TLS / native) setup — TIER 3

**Anchor:** `#net-encryption` · **task-id:** `net-encryption`

### When it applies
Encrypt client-server traffic via Oracle native network encryption (sqlnet.ora) and/or
TLS/TCPS. Host op (edits sqlnet.ora/listener.ora; restarts the listener) — cannot go
through SQLcl MCP.

### Procedure A — native encryption (no certs; fast)
Edit `$ORACLE_HOME/network/admin/sqlnet.ora` on server (and clients):
```
# 19c & 23ai. On 23ai do NOT use removed weak algos (DES/3DES/MD5/RC4).
SQLNET.ENCRYPTION_SERVER = REQUIRED
SQLNET.ENCRYPTION_TYPES_SERVER = (AES256)
SQLNET.CRYPTO_CHECKSUM_SERVER = REQUIRED
SQLNET.CRYPTO_CHECKSUM_TYPES_SERVER = (SHA256)
```
No restart needed for new connections to pick up sqlnet.ora, but bounce the listener to
be safe. Verify:
```sql
SELECT network_service_banner FROM v$session_connect_info
 WHERE sid = SYS_CONTEXT('USERENV','SID');   -- shows AES256 crypto banner
```

### Procedure B — TLS / TCPS (certificates)
1. Create a wallet with `orapki`, add the server cert + CA.
2. `listener.ora`: add a `(PROTOCOL=TCPS)(HOST=...)(PORT=2484)` endpoint + `WALLET_LOCATION`.
3. `sqlnet.ora`: `WALLET_LOCATION`, `SSL_VERSION = 1.2 or 1.3`, `SQLNET.AUTHENTICATION_SERVICES=(TCPS,...)`.
4. `lsnrctl reload` / restart listener (host op). On 23ai prefer TLS 1.3; avoid TLS 1.0/1.1.

### Verification / rollback
- `tnsping` and a TCPS connection succeed; `v$session_connect_info` banner shows TLS.
- Rollback: revert sqlnet.ora/listener.ora from the saved copy and reload the listener.
  Set `SQLNET.ENCRYPTION_SERVER = ACCEPTED` (instead of REQUIRED) to avoid locking out
  unconfigured clients during rollout.

---

<a id="data-redaction"></a>
## 5. Data Redaction configuration — TIER 3 (Advanced Security Option)

**Anchor:** `#data-redaction` · **task-id:** `data-redaction`

### When it applies
Mask sensitive column values at query time (no change to stored data) using
`DBMS_REDACT`. Use `scripts/checks/sensitive_data_discovery.*` first to find candidates.

### Procedure (19c & 23ai — identical API)
```sql
-- Full redaction of an SSN-style column (returns a fixed default):
BEGIN
  DBMS_REDACT.ADD_POLICY(
    object_schema => 'HR', object_name => 'EMPLOYEES',
    column_name   => 'SSN', policy_name => 'redact_emp_ssn',
    function_type => DBMS_REDACT.FULL,
    expression    => '1=1');            -- applies to everyone; refine with SYS_CONTEXT
END;
/
-- Partial redaction (e.g. show last 4 of a card number):
BEGIN
  DBMS_REDACT.ADD_POLICY(
    object_schema=>'FIN', object_name=>'CARDS', column_name=>'PAN',
    policy_name=>'redact_pan', function_type=>DBMS_REDACT.PARTIAL,
    function_parameters=>'VVVVVVVVVVVVFFFF,VVVV-VVVV-VVVV-VVVV,*,1,12',
    expression=>'SYS_CONTEXT(''USERENV'',''SESSION_USER'') != ''FIN_ADMIN''');
END;
/
```

### Verification / rollback
```sql
SELECT object_owner, object_name, column_name, function_type FROM redaction_columns;
```
- Exempt trusted users: grant `EXEMPT REDACTION POLICY`.
- Rollback: `DBMS_REDACT.DROP_POLICY(object_schema=>'HR', object_name=>'EMPLOYEES', policy_name=>'redact_emp_ssn');`
  (fully reverses — stored data was never changed).

---

<a id="vpd"></a>
## 6. Virtual Private Database (VPD) setup — TIER 3

**Anchor:** `#vpd` · **task-id:** `vpd` · EE feature, no extra option.

### Procedure (19c & 23ai — identical API)
```sql
-- 1) Policy function returns a predicate appended to every query on the table.
CREATE OR REPLACE FUNCTION hr.emp_dept_pred(p_schema VARCHAR2, p_obj VARCHAR2)
  RETURN VARCHAR2 AS
BEGIN
  RETURN 'department_id = SYS_CONTEXT(''app_ctx'',''dept_id'')';
END;
/
-- 2) Attach it:
BEGIN
  DBMS_RLS.ADD_POLICY(
    object_schema=>'HR', object_name=>'EMPLOYEES',
    policy_name=>'emp_dept_policy', function_schema=>'HR',
    policy_function=>'EMP_DEPT_PRED',
    statement_types=>'SELECT,INSERT,UPDATE,DELETE');
END;
/
```

### Verification / rollback
```sql
SELECT object_name, policy_name, enable FROM dba_policies WHERE object_owner='HR';
```
- Rollback: `DBMS_RLS.DROP_POLICY(object_schema=>'HR', object_name=>'EMPLOYEES', policy_name=>'emp_dept_policy');`
- Disable without dropping: `DBMS_RLS.ENABLE_POLICY(... , enable=>FALSE);`
- Caution: a broken policy function can block ALL access to the table — test with a
  permissive predicate (`'1=1'`) first, and have `EXEMPT ACCESS POLICY` ready for break-glass.

---

<a id="database-vault"></a>
## 7. Database Vault configuration — TIER 3 (Database Vault option)

**Anchor:** `#database-vault` · **task-id:** `database-vault`

### When it applies
Enforce separation of duties / restrict even DBA access to sensitive data via realms and
command rules. **Enabling DV restructures the privilege model** — SYS loses blanket data
access; you MUST create a DV Owner and DV Account Manager first or you can lock yourself out.

### Procedure (19c & 23ai)
```sql
-- 1) Register DV (creates DVSYS/DVF). AS SYSDBA, interactive.
EXEC DVSYS.CONFIGURE_DV(dvowner_uname=>'DV_OWNER', dvacctmgr_uname=>'DV_ACCTMGR');
-- 2) Run the DV enable utility, then restart the DB:
@?/rdbms/admin/utlrp.sql
-- 3) As DV_OWNER, enable Database Vault:
EXEC DBMS_MACADM.ENABLE_DV;     -- restart required after enable
-- 4) Create a realm protecting HR, add authorised participants:
BEGIN
  DBMS_MACADM.CREATE_REALM(realm_name=>'HR Realm', description=>'Protect HR',
    enabled=>'Y', audit_options=>DBMS_MACUTL.G_REALM_AUDIT_FAIL);
  DBMS_MACADM.ADD_OBJECT_TO_REALM('HR Realm','HR','%','%');
  DBMS_MACADM.ADD_AUTH_TO_REALM('HR Realm','HR_ADMIN');
END;
/
```

### Verification / rollback
```sql
SELECT * FROM dba_dv_status;       -- DV_CONFIGURE_STATUS / DV_ENABLE_STATUS = TRUE
SELECT name, enabled FROM dvsys.dba_dv_realm;
```
- Rollback: `EXEC DBMS_MACADM.DISABLE_DV;` (as DV_OWNER) + restart. Keep the DV_OWNER /
  DV_ACCTMGR credentials safe — losing them while DV is enabled is a serious incident.

---

<a id="avdf"></a>
## 8. Audit Vault & Database Firewall (AVDF) management — TIER 3

**Anchor:** `#avdf` · **task-id:** `avdf`

### When it applies
Centralise audit collection and SQL firewalling across many databases. AVDF is a
separate appliance (Audit Vault Server + Database Firewall) plus an agent on each target.
This is a multi-host deployment — entirely operator/vendor-driven; defer to AVDF docs.

### High-level procedure (outline only — follow Oracle AVDF guide for the version)
1. Deploy/patch the Audit Vault Server appliance; register the Database Firewall.
2. On each target DB host: deploy the AVDF **agent**, start it, activate it from AV console.
3. Register the target in AV; create an **audit trail** (UNIFIED/TABLE/DIRECTORY) and start collection.
4. (Optional firewall) Configure monitoring point (monitoring-only or blocking) + policies.
5. Build retention, alerts, and compliance reports in the AV console.

### Verification / rollback
- AV console shows the target "active" and audit-trail collection "started".
- Rollback: stop the audit trail in AV, deactivate + remove the agent on the host; no
  in-DB structural change is reversed by AVDF removal itself (it reads existing audit).
- 23ai targets require a recent AVDF release — confirm compatibility before onboarding.

---

<a id="cve-patch"></a>
## 9. Security CVE patch apply — TIER 3 (host + structural)

**Anchor:** `#cve-patch` · **task-id:** `cve-patch`

### When it applies
Apply a Critical Patch Update / Release Update (RU) or one-off security fix. Use
`scripts/checks/cve_patch_assess.*` first to capture the BEFORE level and confirm the gap.
APPLY is host-level (OPatch) + structural (datapatch) + needs downtime → never automated.

### Pre-flight
- [ ] RMAN backup valid; spfile/pfile saved. Data Guard: patch standbys first per Oracle MOS.
- [ ] Patch staged; `opatch lsinventory` and `opatch prereq CheckConflictAgainstOHWithDetail` clean.
- [ ] Right `ORACLE_HOME`; correct OPatch version (`opatch version`).

### Procedure (19c & 23ai — same RU model)
```bash
# 1) Stop services (host). Single instance:
$ORACLE_HOME/bin/sqlplus / as sysdba <<'EOF'
SHUTDOWN IMMEDIATE;
EXIT;
EOF
lsnrctl stop
# (Data Guard / RAC: follow the rolling-patch order in the patch README.)

# 2) Apply the patch with OPatch:
cd /stage/<patch_id>
$ORACLE_HOME/OPatch/opatch apply

# 3) Restart and run datapatch (loads SQL changes into the DB / each PDB):
$ORACLE_HOME/bin/sqlplus / as sysdba <<'EOF'
STARTUP;
EXIT;
EOF
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Verification
```sql
SELECT patch_id, action, status, description FROM dba_registry_sqlpatch ORDER BY action_time DESC;
SELECT comp_name, status FROM dba_registry WHERE status <> 'VALID';   -- expect no rows
```
Re-run `cve_patch_assess.*` — new RU present, `invalid_registry_components=0`.

### Rollback / abort
```bash
$ORACLE_HOME/OPatch/opatch rollback -id <patch_id>
$ORACLE_HOME/OPatch/datapatch -verbose         # after restart, to roll back SQL changes
```
If `datapatch` leaves components INVALID, run `@?/rdbms/admin/utlrp.sql`. If the patch is
irrecoverable, restore from the pre-patch backup. **Never** skip `datapatch` — an applied
binary patch without datapatch leaves the DB inconsistent.

---

<a id="unified-audit"></a>
## 10. Unified Audit — create a custom policy — TIER 3 (operator-driven DDL)

**Anchor:** `#unified-audit` · **task-id:** `unified-audit`

The T2 wrapper `configure_unified_audit.*` only ENABLES/DISABLES an already-defined
policy. Creating a custom policy is a deliberate design decision (what to audit) → here.

```sql
-- Example: audit all actions by a privileged role + all SELECTs on a sensitive table.
CREATE AUDIT POLICY audit_sensitive_access
  ACTIONS SELECT, INSERT, UPDATE, DELETE ON HR.EMPLOYEES,
  ACTIONS ALL ON FIN.CARDS;
-- Then enable it (or use the T2 wrapper):
AUDIT POLICY audit_sensitive_access;
-- Conditional / by-user variants:
CREATE AUDIT POLICY audit_dba_logons ACTIONS LOGON;
AUDIT POLICY audit_dba_logons BY SYS, SYSTEM;          -- only these users
```
Verify: `SELECT * FROM audit_unified_enabled_policies WHERE policy_name='AUDIT_SENSITIVE_ACCESS';`
Rollback: `NOAUDIT POLICY audit_sensitive_access;` then `DROP AUDIT POLICY audit_sensitive_access;`
(19c & 23ai identical; 23ai keeps the same `CREATE/DROP AUDIT POLICY` grammar.)

---

<a id="priv-analysis"></a>
## 11. Privilege analysis — REVOKE unused privileges — TIER 3

**Anchor:** `#priv-analysis` · **task-id:** `priv-analysis`

The T2 wrapper captures usage; the T1 report lists UNUSED privileges. Actually REVOKING
is structural (can break apps) → operator-driven here, after review.

```sql
-- Review first (read-only, via dba_ai_conn):
SELECT username, sys_priv FROM dba_unused_sysprivs WHERE capture='APP_LEAST_PRIV';
SELECT username, obj_priv, object_owner, object_name FROM dba_unused_objprivs WHERE capture='APP_LEAST_PRIV';

-- Then, after sign-off, revoke ONE at a time (test the app between revokes):
REVOKE SELECT ANY TABLE FROM app_user;
REVOKE SELECT ON hr.salaries FROM app_user;
```
Rollback: re-GRANT the exact privilege you revoked. **Revoke incrementally** — a single
over-broad revoke can break the application. Keep the GRANT statements ready as rollback.

---

<a id="tsdp"></a>
## 12. Deep sensitive-data discovery (TSDP / Oracle Data Safe) — TIER 3

**Anchor:** `#tsdp` · **task-id:** `tsdp`

The T1 `sensitive_data_discovery.*` scans column NAMES (metadata only). Content-based
discovery (sampling actual data) reads real data and is operator-driven.

```sql
-- Transparent Sensitive Data Protection (TSDP): define a sensitive type + feature-discover.
BEGIN
  DBMS_TSDP_MANAGE.ADD_SENSITIVE_TYPE(sensitive_type=>'EMAIL_TYPE', user_comment=>'Email addresses');
  DBMS_TSDP_MANAGE.ADD_SENSITIVE_COLUMN(
    schema_name=>'HR', table_name=>'CONTACTS', column_name=>'EMAIL', sensitive_type=>'EMAIL_TYPE');
END;
/
-- Then associate a protection policy (e.g. redaction) with the sensitive type.
```
For full data-content discovery + masking at scale, use **Oracle Data Safe** (cloud/on-prem
connector) — it samples data and proposes masking formats. Treat any tool that reads real
data as a controlled, audited activity (it can surface PII). Verify via `DBA_TSDP_PROTECTION`.

---

> End of Tier-3 runbooks. Nothing here self-executes. Print the section, complete the
> pre-flight, obtain a token, and run the commands by hand. When in doubt, runbook.
