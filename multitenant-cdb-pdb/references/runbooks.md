# Oracle DBA - Multitenant (CDB / PDB): TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / STRUCTURAL / HA-affecting).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these structural operations. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not relocate, do not drop.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`**. The structural DDL here (`CREATE/DROP
  PLUGGABLE DATABASE`, `CREATE/ALTER PLUGGABLE DATABASE ... RELOCATE`, application
  container DDL) requires a **common user with `SYSDBA`/`SYSOPER` or the relevant
  system privileges** (`CREATE PLUGGABLE DATABASE`, `CREATE LOCKDOWN PROFILE`, etc.).
  When SYSDBA is required, the operator supplies that privileged connection
  **interactively** — it is never the default and never auto-executed.
- **Cross-CDB operations** (relocate, plug-from-another-CDB) need a **database link**
  from the target CDB$ROOT to the source CDB$ROOT, owned by a common user. The link
  credential resolves from the **Oracle Wallet** (proxy / external password store) —
  **never** `user/password` literals in the DDL or these runbooks.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<SRC_PDB>`, `<DBLINK>` are values
  you substitute, not secrets.
- **Logging**: when an operator drives one of these procedures from a wrapper, log
  each significant event with `log_event multitenant <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/multitenant/multitenant.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/multitenant/multitenant.log`
- **Approval gate (every section)**. Before any destructive step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token multitenant <task-id> \
    ".claude/skills/oracle-dba/multitenant-cdb-pdb/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill multitenant -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/multitenant-cdb-pdb/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.
- **Architecture floor**: 19c is CDB-by-default; **23ai is CDB-only (non-CDB is
  desupported)**. Everything here assumes multitenant and operates on the container
  `dba_ai_conn` selects (or `CDB$ROOT` where the DDL requires it).

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with stakeholders.
2. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME`, the **source
       and target CDB names**, and the **PDB name**. Relocating/dropping the wrong PDB
       is the classic catastrophe.
3. [ ] **Backup in hand**: a recent RMAN backup of the source PDB (and an unplug
       manifest where relevant) exists and is verified. For a drop, take a fresh
       backup or unplug-to-manifest FIRST so the PDB is recoverable.
4. [ ] **Free space** confirmed at the destination for datafiles, plus temp/undo and
       (for relocate) redo apply headroom. A clone/relocate can need 100%+ of the
       source PDB size.
5. [ ] **Compatibility**: target CDB `COMPATIBLE` >= source; **same endianness**
       (PLUG/RELOCATE do not convert endianness — that is XTTS, a different skill);
       character set / national character set compatible or convertible; component
       options (e.g. APEX, JVM) present on the target.
6. [ ] **LOCAL UNDO + ARCHIVELOG** on both CDBs (required for hot clone / relocate and
       for online plug). Check `DATABASE_PROPERTIES` (`LOCAL_UNDO_ENABLED`) and
       `V$DATABASE.LOG_MODE`.
7. [ ] **Connectivity**: for cross-CDB work, the wallet-backed DB link from target
       CDB$ROOT to source CDB$ROOT resolves and the listener/service for the source
       is reachable (`tnsping`, `SELECT 1 FROM dual@<DBLINK>`).
8. [ ] **Plug-in violations plan**: know that after PLUG/RELOCATE you must run
       `PDB_PLUG_IN_VIOLATIONS` review and possibly `@$ORACLE_HOME/rdbms/admin/pdb_to_apppdb`
       / datapatch; a PDB that opens RESTRICTED has unresolved violations.
9. [ ] **Data Guard awareness**: on the **primary**, `STANDBYS=ALL` (default) means the
       new/relocated PDB is created on standbys too — the standby must be able to find
       the datafiles (`db_file_name_convert` / `STANDBY_PDB_SOURCE_FILE_*`), else the
       standby stops applying. Coordinate with the Data Guard skill.
10.[ ] **Rollback/abort plan** for this section open in front of you; downtime declared.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | PDB relocation (online, across CDBs) | [`#pdb-relocate`](#pdb-relocate) | `CREATE PLUGGABLE DATABASE ... RELOCATE` |
| 2 | Application container management | [`#app-container`](#app-container) | `CREATE ... AS APPLICATION CONTAINER`, install/upgrade/sync |
| 3 | Plug an unplugged PDB into a CDB | [`#pdb-plug`](#pdb-plug) | `CREATE PLUGGABLE DATABASE ... USING '<manifest>'` |
| 4 | Drop a PDB | [`#pdb-drop`](#pdb-drop) | `DROP PLUGGABLE DATABASE ... INCLUDING/KEEP DATAFILES` |
| 5 | Drop a lockdown profile (escape hatch) | [`#lockdown-drop`](#lockdown-drop) | `DROP LOCKDOWN PROFILE` |

---

<a id="pdb-relocate"></a>
## 1. PDB relocation (online, across CDBs) — TIER 3 — **L3**

**Anchor:** `#pdb-relocate` · **task-id:** `pdb-relocate`

### When it applies
Move a PDB from a **source CDB** to a **target CDB** with **near-zero downtime**
(consolidation, load rebalancing, host/hardware migration, patch-by-relocate). Oracle
relocation clones the PDB across a DB link while the source stays open, applies redo to
keep the copy current, then performs a brief switchover at `OPEN`. Two relocation modes:

- **`AVAILABILITY MAX`** — minimal downtime; listeners hand off connections, source PDB
  is closed only at the final cut-over.
- **`AVAILABILITY NORMAL`** (default) — slightly longer brownout, no connection hand-off.

> If you only need a **copy** (not a move) prefer a remote clone (`pdb_clone` for local;
> a remote clone uses the same DB-link mechanism but the source remains in place).
> If both CDBs are down or you want a cold move, use **unplug/plug** (`#pdb-plug`).

### Pre-flight checklist (in addition to the universal list)
- [ ] Source and target on the **same platform/endianness** and **target COMPATIBLE >= source**.
- [ ] **LOCAL UNDO + ARCHIVELOG** on both CDBs (mandatory for online relocate).
- [ ] A **common user** on the SOURCE with `CREATE PLUGGABLE DATABASE` + `SYSOPER` (for
      the relocation handshake), reachable via a **wallet-backed DB link** from the
      TARGET CDB$ROOT. Verify: `SELECT 1 FROM dual@<DBLINK>;`
- [ ] **TDE**: if the source PDB is encrypted, the **target keystore is open** and you
      will **export/import the PDB master key** (the relocate carries encrypted data; the
      key must be available on the target). Plan `ADMINISTER KEY MANAGEMENT EXPORT/IMPORT KEYS`.
- [ ] **Services**: note the source PDB's services; after relocate you re-create / let
      them auto-create on the target. Update tnsnames / client connect strings.
- [ ] **Data Guard**: decide `STANDBYS=ALL|NONE`; ensure the target's standby can place
      the relocated datafiles. Coordinate.
- [ ] Approval token. Gate: `require_approval_token multitenant pdb-relocate ...#pdb-relocate`.

### Verify prerequisites (read-only, safe — via `dba_ai_conn`)
```sql
-- On BOTH CDB$ROOTs:
SELECT name, cdb, log_mode, open_mode FROM v$database;                                 -- expect LOG_MODE=ARCHIVELOG
SELECT property_value FROM database_properties WHERE property_name='LOCAL_UNDO_ENABLED'; -- expect TRUE
SELECT version_full FROM v$instance;                                                   -- target >= source compat
-- On TARGET CDB$ROOT, confirm the DB link to the source resolves (wallet-backed):
SELECT name, open_mode FROM v$pdbs@<DBLINK>;                                            -- lists source PDBs
-- TDE state (if encrypted):
SELECT con_id, status, wallet_type FROM v$encryption_wallet;                            -- target OPEN
```

### Execution (STRUCTURAL/online — only after token accepted)
> 19c and 23ai: **same `RELOCATE` syntax.** 23ai adds smoother session draining; the
> command form is unchanged. Run all DDL **from the TARGET CDB$ROOT** (SYSDBA-class).

```sql
-- 1) (TARGET CDB$ROOT) Create the relocated PDB across the DB link. The source PDB must
--    be OPEN READ WRITE; Oracle hot-clones it and keeps applying redo until cut-over.
CREATE PLUGGABLE DATABASE <PDB_NAME>
  FROM <PDB_NAME>@<DBLINK>
  RELOCATE [AVAILABILITY MAX]            -- omit for NORMAL; MAX enables connection hand-off
  -- file placement on the target (OMF: usually omit and rely on db_create_file_dest):
  -- FILE_NAME_CONVERT=('/u02/src/<PDB>/','/u02/tgt/<PDB>/')
  -- STORAGE (MAXSIZE 200G)
  ;

-- 2) (TARGET) Open the relocated PDB READ WRITE. This performs the final switchover:
--    the source PDB is closed/dropped automatically as part of the relocate cut-over.
ALTER PLUGGABLE DATABASE <PDB_NAME> OPEN READ WRITE;

-- 3) (TARGET) Persist its open mode so a CDB restart re-opens it (or use save_pdb_state.sh):
ALTER PLUGGABLE DATABASE <PDB_NAME> SAVE STATE;
```

TDE-encrypted PDB (additional steps, only if encrypted):
```sql
-- BEFORE relocate, on SOURCE PDB: export the PDB key to a file the target can read.
ADMINISTER KEY MANAGEMENT EXPORT ENCRYPTION KEYS WITH SECRET "<one-time-secret>"
  TO '/secure/path/<PDB>_key.exp' FORCE KEYSTORE IDENTIFIED BY EXTERNAL STORE;
-- AFTER open on TARGET PDB: import it.
ADMINISTER KEY MANAGEMENT IMPORT ENCRYPTION KEYS WITH SECRET "<one-time-secret>"
  FROM '/secure/path/<PDB>_key.exp' FORCE KEYSTORE IDENTIFIED BY EXTERNAL STORE WITH BACKUP;
```

### Verification
```sql
-- (TARGET CDB$ROOT)
SELECT name, open_mode, restricted FROM v$pdbs WHERE name='<PDB_NAME>';  -- READ WRITE, RESTRICTED=NO
SELECT name, cause, type, message FROM pdb_plug_in_violations
  WHERE name='<PDB_NAME>' AND status<>'RESOLVED';                        -- expect no rows
SELECT state FROM dba_pdb_saved_states s JOIN v$pdbs p ON p.con_id=s.con_id
  WHERE p.name='<PDB_NAME>';                                             -- saved
-- (SOURCE CDB$ROOT) the PDB should be gone after a successful relocate:
SELECT name FROM v$pdbs WHERE name='<PDB_NAME>';                         -- expect no rows
```
- [ ] Application connect test against the **new** service on the target succeeds.
- [ ] If RESTRICTED: resolve violations (run `datapatch`, install missing options),
      then `ALTER PLUGGABLE DATABASE <PDB_NAME> CLOSE; ... OPEN;`.
- [ ] `log_event multitenant pdb-relocate T3 false ok ...` recorded.

### Rollback / abort guidance
- **Before step 2 (`OPEN`)**: the relocate is not committed. Abort with
  `DROP PLUGGABLE DATABASE <PDB_NAME> INCLUDING DATAFILES;` on the TARGET — the source
  PDB is untouched and still open. No data lost.
- **If the relocate errors mid-clone**: clean up the partial target PDB (drop including
  datafiles), fix the cause (DB link, space, key, file convert), and re-run from step 1.
- **After step 2 (`OPEN`)**: the source PDB has been dropped as part of cut-over. To
  "undo", relocate back the other direction, or restore the source PDB from the backup
  taken in pre-flight (`#pdb-plug` from the unplug manifest, or RMAN PDB restore — see
  the backup-and-recovery skill `#media-recover` / PDB PITR).
- **Never** leave both source and target PDBs open READ WRITE with the same data — that
  is a split-brain of application state.

---

<a id="app-container"></a>
## 2. Application container management — TIER 3 — **L3**

**Anchor:** `#app-container` · **task-id:** `app-container`

### When it applies
Manage an **application container**: a special CDB construct with an **application root**
(holding shared application objects — common code, seed data, metadata) and one or more
**application PDBs** that share them via **application common objects**. Used for SaaS /
multi-tenant apps where every tenant PDB runs the same versioned schema. Operations:
**create** the application root, **install / upgrade / patch** an application (versioned),
and **synchronise** application PDBs to a version.

> This is genuinely advanced and **structural**. A botched application upgrade can leave
> every application PDB out of sync. Always test in non-prod first and take backups.

### Key concepts (so the commands make sense)
- **Application root** = a PDB created `AS APPLICATION CONTAINER`. You connect into it and
  run versioned **application install/upgrade/patch** blocks bracketed by
  `ALTER PLUGGABLE DATABASE APPLICATION <app> BEGIN INSTALL/UPGRADE/PATCH ... END ...`.
- **Application PDB** = a normal PDB created **while connected to the application root**;
  it inherits application common objects and must be **synced** to an application version
  with `ALTER PLUGGABLE DATABASE APPLICATION <app> SYNC`.
- **Application seed** (optional) = a template application PDB for fast provisioning.
- `DBA_APPLICATIONS`, `DBA_APP_VERSIONS`, `DBA_APP_PDB_STATUS`, `DBA_APP_STATEMENTS`
  are your inventory/diagnostic views.

### Pre-flight checklist (in addition to the universal list)
- [ ] You are operating on the correct **application root** (not CDB$ROOT, not a plain PDB).
      `SELECT application_root, application_pdb FROM dba_pdbs WHERE pdb_name=SYS_CONTEXT('USERENV','CON_NAME');`
- [ ] The **application version string** is decided and unique (e.g. `1.0.0` -> `1.1.0`).
- [ ] Backup of the application root **and** every application PDB taken (an upgrade
      changes shared objects that all application PDBs see).
- [ ] Change tested in non-prod; the exact DDL/DML to run inside the
      `BEGIN UPGRADE ... END UPGRADE` block is reviewed.
- [ ] Maintenance window: application PDBs may serve stale/old version until synced.
- [ ] Approval token. Gate: `require_approval_token multitenant app-container ...#app-container`.

### Execution (STRUCTURAL — only after token accepted)
> 19c and 23ai: application-container DDL is the **same**. 23ai improves application
> sync and adds finer privilege control; command forms below are unchanged. All run via
> a SYSDBA-class common user; read-only inventory is fine via `dba_ai_conn`.

**(a) Create the application root + an application PDB**
```sql
-- (CDB$ROOT) create the application root.
CREATE PLUGGABLE DATABASE <APPROOT> AS APPLICATION CONTAINER
  ADMIN USER <appadmin> IDENTIFIED BY EXTERNAL STORE      -- wallet; never a literal password
  -- FILE_NAME_CONVERT=('/pdbseed/','/<approot>/')   -- if not using OMF
  ;
ALTER PLUGGABLE DATABASE <APPROOT> OPEN READ WRITE;
ALTER PLUGGABLE DATABASE <APPROOT> SAVE STATE;

-- create an application PDB INSIDE the application root:
ALTER SESSION SET CONTAINER = <APPROOT>;
CREATE PLUGGABLE DATABASE <APPPDB> ADMIN USER <padmin> IDENTIFIED BY EXTERNAL STORE;
ALTER PLUGGABLE DATABASE <APPPDB> OPEN READ WRITE;
```

**(b) Install an application (version it)**
```sql
ALTER SESSION SET CONTAINER = <APPROOT>;
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> BEGIN INSTALL '1.0.0';
  -- shared objects: DATA LINK / METADATA LINK / EXTENDED DATA LINK as appropriate
  CREATE TABLESPACE app_data DATAFILE SIZE 100M AUTOEXTEND ON;
  CREATE TABLE appadmin.config SHARING=DATA   (k VARCHAR2(64) PRIMARY KEY, v VARCHAR2(4000));
  CREATE TABLE appadmin.tenant SHARING=METADATA(id NUMBER PRIMARY KEY, name VARCHAR2(128));
  CREATE OR REPLACE PACKAGE appadmin.api SHARING=METADATA AS ... END;
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> END INSTALL '1.0.0';
```

**(c) Sync application PDBs to the installed/upgraded version**
```sql
ALTER SESSION SET CONTAINER = <APPPDB>;
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> SYNC;     -- pulls latest version into this PDB
-- or sync ALL application PDBs at once from the application root:
-- ALTER SESSION SET CONTAINER = <APPROOT>;
-- ALTER PLUGGABLE DATABASE APPLICATION ALL SYNC;
```

**(d) Upgrade an application (online for app PDBs that stay on the old version until sync)**
```sql
ALTER SESSION SET CONTAINER = <APPROOT>;
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> BEGIN UPGRADE '1.0.0' TO '1.1.0';
  ALTER TABLE appadmin.tenant ADD (region VARCHAR2(32));
  CREATE OR REPLACE PACKAGE appadmin.api SHARING=METADATA AS ... END;   -- new behaviour
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> END UPGRADE TO '1.1.0';
-- then sync each application PDB (c) during its own window.
```

**(e) Patch (small, non-structural change)**
```sql
ALTER SESSION SET CONTAINER = <APPROOT>;
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> BEGIN PATCH 101 MINIMUM VERSION '1.1.0';
  UPDATE appadmin.config SET v='enabled' WHERE k='feature_x';
ALTER PLUGGABLE DATABASE APPLICATION <APPNAME> END PATCH 101;
```

### Verification
```sql
SELECT app_name, app_version, app_status FROM dba_applications WHERE app_name=UPPER('<APPNAME>');
SELECT app_name, app_version, app_status FROM dba_app_versions WHERE app_name=UPPER('<APPNAME>');
-- per application PDB sync status (run in the application root):
SELECT con_id, app_name, app_version, app_status FROM dba_app_pdb_status WHERE app_name=UPPER('<APPNAME>');
SELECT name, open_mode, restricted FROM v$pdbs;     -- app PDBs READ WRITE, not RESTRICTED
```
- [ ] Every application PDB reports the expected `app_version` and `app_status=NORMAL`.
- [ ] Application smoke test in each synced PDB passes.

### Rollback / abort guidance
- **Inside a `BEGIN UPGRADE/INSTALL/PATCH ... END`**: if a statement fails, the block is
  not committed as a version — fix the statement and re-run the whole block (drop/recreate
  the half-made version if Oracle recorded it: `... BEGIN UPGRADE` again to the same target).
- **Application PDBs are isolated until `SYNC`** — an upgrade that proves bad can be left
  unsynced on production PDBs while you investigate; they keep running the prior version.
- **To revert a synced PDB**: there is no in-place downgrade of an application version.
  Roll back by restoring that application PDB from the pre-change backup, or by authoring
  a compensating UPGRADE to a new higher version that reverses the change, then SYNC.
- Dropping the whole application container: close + `DROP PLUGGABLE DATABASE <APPROOT>
  INCLUDING DATAFILES` (drops all its application PDBs) — treat as `#pdb-drop`, with the
  same backup-first discipline, multiplied across every tenant PDB.

---

<a id="pdb-plug"></a>
## 3. Plug an unplugged PDB into a CDB — TIER 3

**Anchor:** `#pdb-plug` · **task-id:** `pdb-plug`

### When it applies
Create a PDB in a target CDB **from an unplug manifest** (`.xml` describing datafiles, or a
single `.pdb` archive) produced by `pdb_unplug.{sh,ps1}` (T2) or by an `UNPLUG INTO` on
another CDB. This is the destructive/structural follow-on the T2 unplug deliberately
stops short of.

### Pre-flight checklist (plus universal list)
- [ ] Manifest (`.xml` or `.pdb`) present and readable by the target instance; datafiles
      reachable (for `.xml`, the paths inside it must resolve or be converted).
- [ ] **Compatibility check passes** (run `DBMS_PDB.CHECK_PLUG_COMPATIBILITY` first — see
      below). Same endianness; target COMPATIBLE >= source; options present.
- [ ] Decide the datafile disposition: `NOCOPY` (use files in place — fastest, but the
      source files become this CDB's), `COPY` (duplicate into the target — keeps source
      reusable), or `MOVE`. For a `.pdb` archive, files are extracted (`AS CLONE`).
- [ ] Use `AS CLONE` when the source PDB still exists anywhere, to force a new GUID/DBID
      and avoid conflicts.
- [ ] Approval token. Gate: `require_approval_token multitenant pdb-plug ...#pdb-plug`.

### Verify compatibility BEFORE plugging (read-only, safe)
```sql
-- (TARGET CDB$ROOT) Confirm the manifest is compatible with this CDB.
SET SERVEROUTPUT ON
BEGIN
  IF DBMS_PDB.CHECK_PLUG_COMPATIBILITY(pdb_descr_file => '/path/<PDB>.xml',
                                       pdb_name       => '<PDB_NAME>') THEN
    DBMS_OUTPUT.PUT_LINE('COMPATIBLE');
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOT COMPATIBLE — inspect PDB_PLUG_IN_VIOLATIONS');
  END IF;
END;
/
SELECT name, cause, type, status, message FROM pdb_plug_in_violations ORDER BY time;
```

### Execution (STRUCTURAL — only after token accepted)
> 19c and 23ai: same `USING` syntax. 23ai supports `.pdb` archives and `.xml` on both.

```sql
-- (TARGET CDB$ROOT) Choose ONE datafile disposition.
CREATE PLUGGABLE DATABASE <PDB_NAME> USING '/path/<PDB>.xml'
  COPY                                   -- or NOCOPY (in place) / MOVE
  FILE_NAME_CONVERT=('/src/<PDB>/','/tgt/<PDB>/')   -- map source paths to target
  -- AS CLONE                            -- add when the source PDB still exists (new GUID/DBID)
  ;
-- From a single .pdb archive:
-- CREATE PLUGGABLE DATABASE <PDB_NAME> USING '/path/<PDB>.pdb'
--   FILE_NAME_CONVERT=('/tmp/extract/','/tgt/<PDB>/');

ALTER PLUGGABLE DATABASE <PDB_NAME> OPEN READ WRITE;
-- Resolve any post-plug violations (datapatch etc.) if it opened RESTRICTED:
-- $ORACLE_HOME/OPatch ... ; @?/rdbms/admin/datapatch  (host side)
ALTER PLUGGABLE DATABASE <PDB_NAME> SAVE STATE;
```

### Verification
```sql
SELECT name, open_mode, restricted FROM v$pdbs WHERE name='<PDB_NAME>';     -- READ WRITE, RESTRICTED=NO
SELECT name, cause, message FROM pdb_plug_in_violations
  WHERE name='<PDB_NAME>' AND status<>'RESOLVED';                           -- expect none
```

### Rollback / abort guidance
- If the plug fails or opens RESTRICTED with unfixable violations: `ALTER PLUGGABLE
  DATABASE <PDB_NAME> CLOSE IMMEDIATE;` then `DROP PLUGGABLE DATABASE <PDB_NAME> KEEP
  DATAFILES;` (KEEP so you can retry from the same manifest/files). Re-run after fixing.
- With `NOCOPY`, the source datafiles are now owned by this CDB; to truly roll back you
  must restore the source PDB from backup. Prefer `COPY`/`AS CLONE` when you want the
  source to remain usable.

---

<a id="pdb-drop"></a>
## 4. Drop a PDB — TIER 3 (DESTRUCTIVE)

**Anchor:** `#pdb-drop` · **task-id:** `pdb-drop`

### When it applies
Permanently remove a PDB. `INCLUDING DATAFILES` deletes the datafiles from disk (true
destroy); `KEEP DATAFILES` removes the PDB from the CDB but leaves files (so it can be
re-plugged). This is the destructive operation the clone/unplug wrappers refuse.

### Pre-flight checklist (plus universal list)
- [ ] **You will lose this PDB's data.** A current backup OR an unplug manifest exists and
      is verified. For "decommission but keep recoverable", prefer **unplug** (T2,
      `pdb_unplug`) + `DROP ... KEEP DATAFILES` over `INCLUDING DATAFILES`.
- [ ] Correct PDB name triple-checked; no application still pointing at it.
- [ ] Data Guard: dropping on the primary drops it on standbys too (with `STANDBYS=ALL`).
- [ ] Approval token. Gate: `require_approval_token multitenant pdb-drop ...#pdb-drop`.

### Execution (DESTRUCTIVE — only after token accepted)
> 19c and 23ai: identical. A PDB must be **closed** (MOUNTED) before drop.

```sql
-- (CDB$ROOT)
ALTER PLUGGABLE DATABASE <PDB_NAME> CLOSE IMMEDIATE;

-- Recoverable form (keep files so you can re-plug):
ALTER SESSION SET CONTAINER = CDB$ROOT;
DROP PLUGGABLE DATABASE <PDB_NAME> KEEP DATAFILES;

-- True destroy (irreversible — files deleted):
-- DROP PLUGGABLE DATABASE <PDB_NAME> INCLUDING DATAFILES;
```

### Verification
```sql
SELECT COUNT(*) FROM cdb_pdbs WHERE pdb_name=UPPER('<PDB_NAME>');   -- expect 0
SELECT name FROM v$pdbs WHERE name=UPPER('<PDB_NAME>');             -- expect no rows
```

### Rollback / abort guidance
- **`KEEP DATAFILES`**: re-plug from the files (`#pdb-plug`, build a manifest with
  `DBMS_PDB.DESCRIBE` if you didn't unplug first) — recoverable.
- **`INCLUDING DATAFILES`**: not reversible. Restore the PDB from the RMAN backup taken in
  pre-flight (backup-and-recovery skill) or re-plug from a prior unplug manifest.

---

<a id="lockdown-drop"></a>
## 5. Drop a lockdown profile (escape hatch) — TIER 3

**Anchor:** `#lockdown-drop` · **task-id:** `lockdown-drop`

### When it applies
Remove a lockdown profile entirely. The T2 `lockdown_profile` wrapper only creates/edits
rules and assigns/clears `PDB_LOCKDOWN`; dropping the whole profile is structural because
any PDB still referencing it must be detached first or it loses its security posture.

### Pre-flight checklist (plus universal list)
- [ ] No PDB still has `PDB_LOCKDOWN` set to this profile. Find them:
      `SELECT con_id, value FROM v$system_parameter2 WHERE name='pdb_lockdown';` (per PDB
      via `ALTER SESSION SET CONTAINER`), or audit each PDB. Clear each with the T2
      wrapper: `lockdown_profile --action assign --profile NONE --pdb <PDB> --execute`.
- [ ] You understand that after drop, those PDBs run **without** the disable rules.
- [ ] Approval token. Gate: `require_approval_token multitenant lockdown-drop ...#lockdown-drop`.

### Execution (STRUCTURAL — only after token accepted)
```sql
-- (CDB$ROOT) after clearing PDB_LOCKDOWN on every PDB that referenced it:
DROP LOCKDOWN PROFILE <PROFILE_NAME>;
```

### Verification
```sql
SELECT COUNT(*) FROM dba_lockdown_profiles WHERE lockdown_profile_name=UPPER('<PROFILE_NAME>');  -- 0
```

### Rollback / abort guidance
- Re-create the profile and its rules with the T2 wrapper (`--action apply`), then
  re-assign to each PDB (`--action assign`). Keep the rule list under version control so a
  rebuild is exact.

---

> **End of TIER-3 runbooks.** Everything routine (status, open/close, save state, clone,
> unplug-to-manifest, CDB resource plan, lockdown rules/assignment) is **T1/T2** and lives
> in `scripts/` + `sql/` with `--dry-run` defaults. If a request needs anything in this
> file, **print the section, stop, and require a human approval token.** When in doubt,
> runbook.
