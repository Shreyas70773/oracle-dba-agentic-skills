# Oracle DBA - Decommissioning & Lifecycle End: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / IRREVERSIBLE / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these actions. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not drop, do not destroy, do not purge.
>
> **Decommissioning is uniquely unforgiving: there is no "undo" once data is gone.**
> The final RMAN KEEP backup (`scripts/final_backup.*`, T2) and the archival export
> (`scripts/archive_export.*`, T2) are your only safety net. Verify them FIRST.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA` / `AS SYSKM`** (drop, key destruction, and
  `STARTUP`/`SHUTDOWN` genuinely need it). When SYSDBA/SYSKM is required, the
  operator supplies that privileged connection **interactively** - it is never the
  default and never auto-executed.
- **RMAN / OS tools** (DBCA, srvctl, expdp, shred, sdelete) connect with **OS / wallet
  authentication only**. **NEVER** put `user/password@db` on any command line.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<CDB_NAME>`, `<PDB>`, `<DB_UNIQUE_NAME>`
  are values you substitute, not secrets. **Never print or export TDE key material.**
- **Logging**: when an operator drives one of these procedures, log each significant
  event with `log_event decommission <task> T3 false <outcome> ...`. Canonical paths:
  - Linux:   `/var/log/oracle-dba/decommission/decommission.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/decommission/decommission.log`
- **Approval gate (every section)**. Before any destructive step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token decommission <task-id> \
    ".claude/skills/oracle-dba/decommissioning-lifecycle-end/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill decommission -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/decommissioning-lifecycle-end/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Decommission/maintenance window confirmed; **business owner sign-off** on
       retirement obtained in writing.
2. [ ] **Final RMAN KEEP backup taken and VERIFIED** (`scripts/final_backup.sh --execute`
       then `final_backup_verify.sql` PASS). This is the legal/restore safety net.
3. [ ] **Archival logical export taken and VERIFIED** if data must be reloadable later
       (`scripts/archive_export.sh --execute`; confirm `datapump_job_status.sql` PASS).
4. [ ] **Retention / legal-hold cleared**: `scripts/checks/retention_compliance.sh`
       reviewed; **no active legal hold** blocks destruction (confirm with Legal/GRC).
5. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `<CDB>`,
       PDB name, `<DB_UNIQUE_NAME>`, host. **Decommissioning the wrong DB is fatal and
       unrecoverable.** Read the value back aloud against the CMDB record.
6. [ ] **Dependencies mapped**: inbound DB links, app connection strings, scheduler
       jobs, GoldenGate/replication, downstream Data Guard standbys, monitoring
       targets, backups/cron, DNS/TNS aliases. Disable/redirect them FIRST.
7. [ ] **Data Guard**: if a standby exists, decide order - normally **decommission the
       standby/Broker config first** (remove from configuration), THEN the primary.
       Defer any role transition to the HA/Data Guard skill.
8. [ ] **Multitenant scope**: is the target a **PDB** (unplug+drop) or the **whole CDB**
       (drop database)? 19c+ is CDB-by-default; 23ai is CDB-only. Pick the correct scope.
9. [ ] **Rollback/abort plan open** in front of you, and a verified path to restore the
       final backup to a scratch host if the retirement decision is reversed.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Database shutdown / decommission (drop) | [`#decommission`](#decommission) | `DROP DATABASE` / PDB unplug+drop / DBCA delete / Grid+oratab cleanup |
| 2 | Schema / object DROP (irreversible) | [`#schema-drop`](#schema-drop) | `DROP USER ... CASCADE` |
| 3 | Data archival & retention-compliance enforcement | [`#data-archival`](#data-archival) | governed purge / legal hold / archive sign-off |
| 4 | Secure data destruction | [`#secure-destruction`](#secure-destruction) | TDE crypto-erase / OS secure wipe / media shred |
| 5 | License / inventory reclamation | [`#license-reclaim`](#license-reclaim) | entitlement return / CMDB / OEM target removal |

---

<a id="decommission"></a>
## 1. Database shutdown / decommission (drop) - TIER 3

**Anchor:** `#decommission` · **task-id:** `db-decommission`

### When it applies
The database has been parked (`scripts/park_database.*`, T2) and the decision is to
**permanently remove it** - delete the datafiles, controlfiles, redo, spfile, and
de-register it from Grid Infrastructure / oratab / the listener. This is the
irreversible end of life. **There is no `STARTUP` after this.** The reversible park
is T2; the drop is T3.

> If only an application's data is being retired but the CDB stays, this is a **PDB
> unplug+drop**, not a `DROP DATABASE`. Choose the right scope (pre-flight step 8).

### Pre-flight checklist (in addition to the universal list)
- [ ] Final KEEP backup + archival export **verified restorable** (ideally test-restore
      to a scratch host before destroying the source).
- [ ] Every dependency from universal step 6 disabled/redirected; confirm **zero**
      inbound sessions over a sustained window.
- [ ] Standby/Broker config removed first if Data Guard (universal step 7).
- [ ] Backups/cron for THIS db disabled so nothing re-creates artifacts post-drop.
- [ ] Approval token in hand. Gate: `require_approval_token decommission db-decommission ...#decommission`.

### Capture final state for the record (read-only, safe - via dba_ai_conn)
```sql
-- run sql/predecommission_inventory.sql via dba_ai_conn (or scripts/predecommission_inventory.sh)
-- preserves identity, size, schemas, links, jobs, DG role, last-backup age as evidence.
@sql/predecommission_inventory.sql
```

### Option A - PDB unplug + drop (retire one PDB, keep the CDB) - 19c & 23ai
```sql
-- Connect AS SYSDBA to the CDB root (interactively-supplied privileged session).
ALTER PLUGGABLE DATABASE <PDB> CLOSE IMMEDIATE INSTANCES=ALL;

-- (Recommended) UNPLUG to an XML/PDB archive first, so the PDB can be re-plugged elsewhere:
ALTER PLUGGABLE DATABASE <PDB> UNPLUG INTO '/u01/archive/<PDB>.pdb';   -- Win: 'D:\archive\<PDB>.pdb'
DROP PLUGGABLE DATABASE <PDB> KEEP DATAFILES;     -- keeps files referenced by the .pdb archive

-- OR, to remove the PDB and its datafiles entirely (no re-plug):
-- DROP PLUGGABLE DATABASE <PDB> INCLUDING DATAFILES;
```
> **23ai delta:** identical syntax; non-CDB does not exist so this is the only data-set
> retirement path inside a multitenant container. Verify with `SELECT name,open_mode
> FROM v$pdbs;` that `<PDB>` is gone.

### Option B - DBCA silent "delete database" (preferred for whole-DB removal) - 19c & 23ai
DBCA cleans datafiles, the OS service / oratab entry, and Grid registration together,
which is why it is preferred over a bare `DROP DATABASE`.
```bash
# Linux. Runs interactively-authenticated; SYS password prompted or via secure response file.
dbca -silent -deleteDatabase \
  -sourceDB <DB_UNIQUE_NAME> \
  -sysDBAUserName SYS \
  -sysDBAPassword <prompted-or-secure-response-file>     # never hardcode; prefer -responseFile
```
```powershell
# Windows
& "$env:ORACLE_HOME\bin\dbca.bat" -silent -deleteDatabase `
  -sourceDB <DB_UNIQUE_NAME> -sysDBAUserName SYS
```
> DBCA also removes the Windows service / Linux oratab line and listener static entry
> it created. Confirm afterwards (verification below).

### Option C - manual `DROP DATABASE` (when DBCA is not usable) - 19c & 23ai
```sql
-- Connect AS SYSDBA (interactive). The database must be MOUNTED EXCLUSIVE and RESTRICTED.
-- For RAC, first reduce to a single instance and disable via srvctl.
SHUTDOWN IMMEDIATE;
STARTUP MOUNT EXCLUSIVE RESTRICT;
DROP DATABASE;        -- deletes ALL datafiles, online redo, controlfiles; archived logs/backups remain
```
Then clean up the surrounding artifacts (host op):
```bash
# Linux: remove the oratab entry, spfile/pfile, adump/diag, listener static reg, wallet (if dedicated).
srvctl disable database -db <DB_UNIQUE_NAME> 2>/dev/null   # if Grid-managed
srvctl remove database  -db <DB_UNIQUE_NAME>               # confirm prompt; removes the Grid resource
# edit /etc/oratab to drop the <SID>:<ORACLE_HOME>:N line
# remove $ORACLE_HOME/dbs/spfile<SID>.ora, orapw<SID>, and the diag/adump dirs if no longer needed
```
```powershell
# Windows: delete the Oracle service created for this SID after DROP DATABASE.
oradim -DELETE -SID <SID>
```
> **Do NOT delete archived-log backups or the final KEEP backup here** - they are the
> retention copy. They are removed (if ever) only per `#data-archival` after the
> retention horizon, with separate approval.

### Verification
```sql
-- From a NEW session (the instance should be gone):
-- attempting to connect should fail (ORA-12514 / no listener service) -> expected.
```
```bash
srvctl status database -db <DB_UNIQUE_NAME>   # expect: not registered / PRCD-1027
ps -ef | grep -i [p]mon_<SID>                 # expect: no pmon process
grep -i "^<SID>:" /etc/oratab                 # expect: no line
lsnrctl status | grep -i <SID>                # expect: no service for the dropped DB
```
- [ ] CMDB / asset record updated to "decommissioned"; monitoring target removed
      (`#license-reclaim`).
- [ ] `log_event decommission db-decommission T3 false ok ...` recorded.

### Rollback / abort guidance
- **Before `DROP DATABASE` / DBCA delete**: fully reversible - just `STARTUP` the parked
  DB. Abort by re-enabling dependencies and re-opening.
- **After the drop**: the only recovery is **restore the verified final KEEP backup to
  a host** (`RESTORE`/`RECOVER DATABASE` - see the backup-and-recovery skill's
  `runbooks.md#media-recover`/`#dr-restore`). This is why pre-flight steps 2-3 are
  mandatory and why you should test-restore before dropping.
- If a drop errors mid-way (e.g. a datafile is in use): do not force OS `rm` on
  datafiles blindly; identify the holding process, stop it, and re-run the drop so the
  controlfile metadata stays consistent.

---

<a id="schema-drop"></a>
## 2. Schema / object DROP (irreversible) - TIER 3

**Anchor:** `#schema-drop` · **task-id:** `schema-drop`

### When it applies
A specific application schema must be **permanently removed** with all its objects
(`DROP USER ... CASCADE`). The reversible step - quarantine (lock + expire) - is the
T2 `scripts/schema_cleanup.*`; this drop is the irreversible follow-up after the
quarantine has soaked and no breakage was observed.

### Pre-flight checklist (plus universal list)
- [ ] Schema has been **quarantined (LOCKED) for a soak period** with no incident.
- [ ] A logical export of the schema exists (`scripts/archive_export.sh --mode schemas
      --schemas <S> --execute`) and is verified.
- [ ] No other schema has objects **dependent** on this one (check below).
- [ ] Schema is **not** `oracle_maintained='Y'` (never drop a dictionary account).
- [ ] Approval token. Gate: `require_approval_token decommission schema-drop ...#schema-drop`.

### Pre-drop dependency / footprint check (read-only, safe - via dba_ai_conn)
```sql
ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';
-- never drop an Oracle-maintained account
SELECT username, account_status, oracle_maintained FROM dba_users WHERE username='<SCHEMA>';
-- object footprint about to be destroyed
SELECT object_type, COUNT(*) FROM dba_objects WHERE owner='<SCHEMA>' GROUP BY object_type ORDER BY 1;
-- cross-schema dependents (views/PLSQL/synonyms that reference this schema)
SELECT owner, name, type, referenced_name FROM dba_dependencies
 WHERE referenced_owner='<SCHEMA>' AND owner<>'<SCHEMA>' FETCH FIRST 100 ROWS ONLY;
-- FK constraints from other schemas pointing into this one
SELECT c.owner, c.table_name, c.constraint_name FROM dba_constraints c
 JOIN dba_constraints r ON c.r_constraint_name=r.constraint_name AND c.r_owner=r.owner
 WHERE r.owner='<SCHEMA>' AND c.owner<>'<SCHEMA>';
```

### Execution (IRREVERSIBLE - token required) - 19c & 23ai
```sql
-- Connect via an authorised admin session (dba_ai_conn is fine; needs DROP USER priv).
-- In multitenant, ensure you are in the correct PDB container first:
ALTER SESSION SET CONTAINER=<PDB>;        -- 19c & 23ai (skip for CDB$ROOT-only schemas)

DROP USER <SCHEMA> CASCADE;               -- removes the user AND every object it owns
```
> `CASCADE` is mandatory if the schema owns objects. This **cannot be rolled back** -
> the data is gone the instant it commits. There is no recyclebin for a dropped user.

### Verification
```sql
SELECT COUNT(*) FROM dba_users   WHERE username='<SCHEMA>';   -- expect 0
SELECT COUNT(*) FROM dba_objects WHERE owner='<SCHEMA>';      -- expect 0
```
- [ ] Application smoke test confirms nothing depended on the schema.
- [ ] `log_event decommission schema-drop T3 false ok ...` recorded.

### Rollback / abort guidance
- **Before the drop**: fully reversible - the schema is merely LOCKED; `ALTER USER
  <SCHEMA> ACCOUNT UNLOCK` restores access.
- **After the drop**: recover via the **logical export** (`impdp` of the schema dump)
  or RMAN **table/schema recovery** to a scratch instance (backup-and-recovery skill
  `runbooks.md#table-recover`). This is why a verified export pre-flight is mandatory.

---

<a id="data-archival"></a>
## 3. Data archival & retention-compliance enforcement - TIER 3

**Anchor:** `#data-archival` · **task-id:** `data-archival`

### When it applies
Producing the **defensible, signed-off long-term archive** of governed data and
enforcing the **retention policy** at end of life: what must be kept (and for how
long), what may be purged, and proving a **legal hold** does not block destruction.
The read-only evidence (`scripts/checks/retention_compliance.*`, T1) and the logical
archive (`scripts/archive_export.*`, T2) are automatable; the **purge / hold-release /
compliance sign-off** is the T3 judgment step here.

### Pre-flight checklist (plus universal list)
- [ ] Records-retention schedule and classification for this data set **in hand** and
      mapped to specific schemas/tablespaces.
- [ ] **Legal/GRC confirmation in writing** that no litigation/regulatory hold applies,
      OR the hold scope is documented and excluded from any purge.
- [ ] Archive target (immutable / WORM storage, vault, or offline media) provisioned
      and access-controlled; archive readability test passed.
- [ ] Approval token. Gate: `require_approval_token decommission data-archival ...#data-archival`.

### Step 1 - Capture the retention posture (read-only, safe)
```sql
-- scripts/checks/retention_compliance.sh  ->  sql/retention_compliance_report.sql
-- app data footprint by owner, ILM/ADO policies, Flashback Data Archive assignments.
@sql/retention_compliance_report.sql
-- Flashback Data Archive (long-term history) detail:
SELECT owner_name, flashback_archive_name, retention_in_days, status FROM dba_flashback_archive;
SELECT owner_name, table_name, flashback_archive_name FROM dba_flashback_archive_tables;
```

### Step 2 - Produce the verified long-term archive (T2 action, run first)
```bash
# Logical archive of the governed data (point-in-time consistent), then verify.
scripts/archive_export.sh --directory <ARCHIVE_DIR> --mode schemas --schemas <S1,S2> \
  --compression METADATA_ONLY --execute
# Cross-version note: if the archive must reload into an OLDER release later, add
# VERSION=<target_compat> to the parfile manually (see version-notes.md). 23ai-only
# datatypes (BOOLEAN/JSON/VECTOR) will not import into 19c.
```
Copy the dump + its log to immutable/WORM storage and record checksums (e.g. `sha256sum`).

### Step 3 - Enforce retention (IRREVERSIBLE purge - token required) - 19c & 23ai
> Only purge data that is **out of retention AND not under hold**. Prefer the least
> destructive granularity (partition drop > table truncate/drop > tablespace drop).
```sql
-- Connect via an authorised admin session in the correct container.
ALTER SESSION SET CONTAINER=<PDB>;          -- if multitenant

-- Example: drop expired partitions (preferred - surgical):
ALTER TABLE <OWNER>.<TABLE> DROP PARTITION <P_EXPIRED> UPDATE GLOBAL INDEXES;

-- Example: purge a whole governed table set that is out of retention:
-- TRUNCATE TABLE <OWNER>.<TABLE>;   -- then DROP if the object itself is retired
-- DROP TABLE <OWNER>.<TABLE> PURGE; -- PURGE bypasses recyclebin (irreversible)

-- Disable a Flashback Data Archive on a table only after its retention is satisfied:
-- ALTER TABLE <OWNER>.<TABLE> NO FLASHBACK ARCHIVE;
```
> **Legal hold:** if any table is under hold, EXCLUDE it explicitly and record the
> exclusion. Never purge held data even if it is "out of retention".

### Verification
```sql
-- Confirm the archive is complete BEFORE trusting the purge:
SELECT state FROM dba_datapump_jobs WHERE job_name=UPPER('<ARCHIVE_JOB>');  -- terminal/clean or absent
-- Confirm purged objects are gone:
SELECT COUNT(*) FROM dba_objects WHERE owner='<OWNER>' AND object_name='<TABLE>';
```
- [ ] Archive checksum recorded and stored separately from the dump.
- [ ] Retention/disposition certificate filed; held data documented as retained.
- [ ] `log_event decommission data-archival T3 false ok ...` recorded.

### Rollback / abort guidance
- **Before purge**: reversible - nothing destroyed; abort by stopping here.
- **After purge**: recover only from the **verified archive** (Step 2) or the final
  KEEP backup. A `DROP ... PURGE` / `TRUNCATE` is not recoverable from the recyclebin.
  This is why Step 2 must complete and verify before Step 3 begins.

---

<a id="secure-destruction"></a>
## 4. Secure data destruction - TIER 3

**Anchor:** `#secure-destruction` · **task-id:** `secure-destruction`

### When it applies
Rendering the retired data **unrecoverable to a forensic standard** (regulatory /
contractual sanitization), beyond a logical `DROP DATABASE`. Two valid methods:
1. **Cryptographic erase** - destroy the TDE master key so encrypted data is
   permanently unreadable (only valid if **all** retained data was TDE-encrypted).
2. **Physical / OS sanitization** - secure-wipe or shred the datafiles, redo, archived
   logs, backups, and any spilled copies (exports, trace, swap).

The read-only readiness assessment (`scripts/checks/destruction_readiness.*`, T1)
chooses/justifies the method; the destruction itself is this T3 step.

### Pre-flight checklist (plus universal list)
- [ ] Retention satisfied (`#data-archival` complete) - destruction is the LAST step.
- [ ] Method chosen and justified by `destruction_readiness.sql`
      (`crypto_erase_viable=YES` only when EVERY permanent tablespace is encrypted).
- [ ] **Inventory of ALL data copies** to destroy: datafiles, online/standby redo,
      controlfiles, archived logs, RMAN backups (incl. the final KEEP once its
      retention ends), Data Pump dumps, OS file copies, snapshots/clones, standby DBs,
      trace/adump, swap/pagefile if it could hold cleartext.
- [ ] Approval token. Gate: `require_approval_token decommission secure-destruction ...#secure-destruction`.

### Method 1 - Cryptographic erase (TDE master-key destruction) - 19c & 23ai
> Connect **AS SYSKM** (or SYSDBA) interactively. **Never export the key first.** Once
> the key is destroyed, all data encrypted under it is unrecoverable by design.
```sql
-- Confirm the keystore and that all permanent data is encrypted (readiness):
@sql/destruction_readiness.sql        -- expect KEYVAL crypto_erase_viable=YES

-- Identify keys (no key material is shown):
SELECT key_id, creation_time, activating_pdbid FROM v$encryption_keys;   -- 19c & 23ai

-- Crypto-erase: destroy the keystore / key material per your keystore type.
-- (Exact statement depends on keystore mode; run interactively after key inventory.)
--   ADMINISTER KEY MANAGEMENT ... AS SYSKM   -- key/keystore destruction family
```
> After crypto-erase, still perform OS sanitization of any UNENCRYPTED artifacts
> (redo, trace, old dumps) - the key only protects TDE-encrypted blocks.

### Method 2 - Physical / OS secure wipe (after `DROP DATABASE`) - host op
```bash
# Linux. Overwrite-then-remove each datafile/backup/dump path from the inventory.
# 'shred' for spinning disk; for SSD/NVMe/copy-on-write FS prefer device-level
# crypto-erase (blkdiscard/nvme format) or shred the LUKS key, as physical overwrite
# is unreliable on flash. Example for files on traditional storage:
for f in /u02/oradata/<SID>/*.dbf /backup/<SID>/* /u01/archive/<SID>/*.dmp; do
  shred -u -z -n 3 "$f"
done
# Then sanitize the underlying volume per the media-sanitization standard
# (NIST SP 800-88: Clear/Purge/Destroy). Record the certificate of destruction.
```
```powershell
# Windows. Use sysinternals sdelete (overwrite + delete). For SSDs, prefer the
# drive's secure-erase / BitLocker key destruction instead of overwrite.
foreach ($f in (Get-ChildItem 'D:\oradata\<SID>','E:\backup\<SID>' -Recurse -File)) {
  & sdelete64.exe -p 3 -nobanner $f.FullName
}
```

### Verification
- [ ] Crypto-erase: attempting to OPEN/READ encrypted data fails with a wallet/key
      error (e.g. ORA-28365 / cannot decrypt) - proves the key is gone.
- [ ] OS wipe: target paths no longer exist; storage/media sanitization certificate
      obtained from the storage team / vendor (NIST SP 800-88 conformant).
- [ ] All copies from the inventory accounted for (datafiles, backups, dumps, standby).
- [ ] `log_event decommission secure-destruction T3 false ok method=<crypto|os|both> ...`.

### Rollback / abort guidance
- **There is NO rollback for secure destruction.** That is its purpose. The only abort
  point is *before* you destroy the key / overwrite the media. Once done, the data is
  gone forever - hence destruction is the final step, after every archive and the
  retention horizon have been satisfied.

---

<a id="license-reclaim"></a>
## 5. License / inventory reclamation - TIER 3

**Anchor:** `#license-reclaim` · **task-id:** `license-reclaim`

### When it applies
Reclaiming the **entitlements, cores/NUP, and option licenses** the retired database
consumed, and updating the **system of record** (CMDB, OEM, LMS posture, support CSI).
This is judgment/process work, not a destructive DB command - it is T3 because it
affects the contractual/financial license position and must not be auto-changed.
The read-only evidence is `scripts/license_inventory.*` (T1).

### Pre-flight checklist (plus universal list)
- [ ] Database actually decommissioned (`#decommission` complete) - you only reclaim
      after the workload is gone, never while it still runs.
- [ ] Current entitlement/usage baseline captured from `license_usage_report.sql`.
- [ ] CMDB / asset owner and Software Asset Management (SAM) contact identified.
- [ ] Approval token. Gate: `require_approval_token decommission license-reclaim ...#license-reclaim`.

### Step 1 - Capture the licensable footprint (read-only, safe)
```sql
-- scripts/license_inventory.sh  ->  sql/license_usage_report.sql
-- cores/sessions footprint, DBA_FEATURE_USAGE_STATISTICS, V$OPTION options, PDB count.
@sql/license_usage_report.sql
```
Record: EE core count (cpu_count / NUM_CPUS), separately-licensed options actually used
(Partitioning, Advanced Compression, Multitenant>3 PDBs, Diagnostics/Tuning Pack, Active
Data Guard, Database Vault, ...), and Multitenant PDB count.

### Step 2 - Reclaim / update the systems of record (process, token-gated)
- [ ] **OEM / Cloud Control**: remove the database + host targets, delete blackouts,
      and stop counting the target in pack usage. (Coordinate with the OEM skill.)
- [ ] **CMDB / asset register**: mark the DB and host "decommissioned"; release the
      allocated cores/NUP back to the pool.
- [ ] **Support CSI / My Oracle Support**: detach the retired system from the CSI if it
      is no longer covered; adjust support renewal scope.
- [ ] **SAM / LMS posture**: update the internal license position so the freed
      entitlements (EE cores, option licenses) are available for redeployment; keep the
      `license_usage_report` output as evidence of what was used at end of life.
- [ ] **Monitoring / cron / backup configs**: ensure all scheduled jobs and agents for
      this DB are removed so nothing re-registers it.

### Verification
- [ ] OEM no longer lists the target; pack/option usage no longer accrues for it.
- [ ] CMDB shows decommissioned + entitlements returned to pool.
- [ ] No orphaned monitoring/backup job references the retired DB.
- [ ] `log_event decommission license-reclaim T3 false ok ...` recorded.

### Rollback / abort guidance
- Reclamation is administrative and reversible up to the point of returning support
  coverage: re-adding an OEM target or a CMDB entry is straightforward. Do **not**
  cancel support CSI coverage until the decommission is fully confirmed and any
  test-restore window has elapsed.

---

> **Reminder:** every procedure above is TIER 3. No `.sh`/`.ps1` performs them; an
> automated agent prints the section and stops with `EX_APPROVAL` (6). The reversible
> precursors - final backup, archival export, park, schema quarantine - are the T2/T1
> scripts in `scripts/`. "When in doubt, runbook." See `references/version-notes.md`
> for 19c-vs-23ai deltas.
