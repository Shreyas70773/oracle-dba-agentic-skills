# Oracle DBA - Cloning, Refresh & Migration: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / structural / migration / cutover).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs the destructive step of any of these. By design,
>   the T2 wrappers in `scripts/` only do read-only prechecks, reversible orchestration
>   (e.g. hot-backup begin/end, `zdmcli -eval`), and dry-run previews — they stop at the
>   destructive boundary and point here.
> - Each runbook requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - Intended workflow: **a human operator reads the runbook, completes the pre-flight,
>   obtains an approval token, then runs the exact commands below by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the relevant
> section** and **STOP** with exit code `EX_APPROVAL` (6) until a human supplies a valid token.
> Do not connect, do not duplicate, do not transport, do not cut over.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named connection
  **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step explicitly says
  `AS SYSDBA`** (e.g. `STARTUP MOUNT NOMOUNT`, `OPEN RESETLOGS`, `CREATE PLUGGABLE DATABASE`
  at the CDB root in some configs). When SYSDBA is required the operator supplies that
  privileged connection **interactively** — never the default, never auto-executed.
- **RMAN / `dgmgrl` / `srvctl` / `zdmcli` / `expdp` / `impdp`** connect with **OS / wallet
  authentication only**. NEVER put `sys/password@db` on a command line. `expdp`/`impdp`
  connect `/@<wallet_alias>` (default `dba_ai_conn`). RMAN uses `target /` or `target @alias`,
  `auxiliary @<aux_alias>`. A target/alias that looks like a password is rejected with
  `ERR_SECRET` (8) by the wrappers.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv, env, files,
  or these runbooks. Placeholders like `<CDB_NAME>`, `<AUX_SID>` are values you substitute.
- **Logging**: when driving a procedure from a wrapper, log each significant event with
  `log_event cloning <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/cloning/cloning.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/cloning/cloning.log`
- **Approval gate (every section)**. Before any destructive step, pass a real change ticket.
  Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token cloning <task-id> \
    ".claude/skills/oracle-dba/cloning-refresh-migration/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill cloning -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/cloning-refresh-migration/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. Placeholders (`""`, `TODO`, `CHANGE_ME`, `none`) are
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise Edition,
  single-instance **and** Data Guard, on-prem. Per-version deltas are called out inline and
  summarised in `references/version-notes.md`. **23ai is CDB-only** (non-CDB desupported) —
  every clone/transport/migration target is a CDB/PDB on 23ai.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with stakeholders.
2. [ ] **Right environment, triple-checked**: `ORACLE_SID` / `ORACLE_HOME` / CDB / PDB / host /
       `DB_UNIQUE_NAME`. Cloning **onto** the wrong target or transporting **into** prod is the
       classic catastrophe. For non-prod refresh/mask, confirm the target is genuinely non-prod.
3. [ ] **Source is protected**: a clone/transport reads the source — confirm you are not putting
       the source into a state (READ ONLY, BEGIN BACKUP) you forget to reverse. Have the
       reverse command ready.
4. [ ] **Free space** confirmed on the target/auxiliary for the full datafile + redo + temp
       footprint, plus archive destination and any staging/transfer area. Clones can need
       100%+ of source datafile size plus archived redo generated during the operation.
5. [ ] **Backups current** on the source (and target if it pre-exists) so you can fall back.
       Note the source `DBID`, SCN/time, and `V$DATABASE.platform_name`.
6. [ ] **Versions/patch levels match** where required (DUPLICATE, snapshot mount, ZDM physical):
       same edition, same patch level, compatible `COMPATIBLE`. Endianness matters for
       transport/snapshot moves (see XTTS/endian).
7. [ ] **TDE / encryption**: if the source uses TDE (encrypted tablespaces), the **keystore /
       wallet must travel** with the data (export the master key, copy the wallet) or the
       clone/transport fails to open encrypted data. Never copy key material in plaintext.
8. [ ] **Data Guard awareness**: cloning from a standby (`DUPLICATE ... FROM ACTIVE` on a
       standby, snapshot of a standby) and transporting off a primary both interact with redo
       apply — coordinate. A snapshot/clone must not disrupt the production DG configuration.
9. [ ] **Communication**: declare the window, and have the rollback/abort plan from this
       section open in front of you.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Task focus |
|---|---------|--------|------------|
| 1 | RMAN DUPLICATE database clone | [`#clone-db`](#clone-db) | `DUPLICATE ... FROM ACTIVE / backup-based` |
| 2 | Snapshot / storage-based clone mount | [`#snapshot-clone`](#snapshot-clone) | mount snapshot, rename, `OPEN RESETLOGS` as new DB |
| 3 | Transportable tablespaces (TTS, same platform) | [`#tts`](#tts) | metadata export + datafile copy + plug-in |
| 4 | Cross-platform transportable tablespaces (XTTS) | [`#xtts`](#xtts) | XTTS incremental + Full Transportable plug-in |
| 5 | Endian conversion (RMAN CONVERT) | [`#endian-convert`](#endian-convert) | `CONVERT DATAFILE/TABLESPACE` byte-order |
| 6 | ZDM migration to cloud — real cutover | [`#zdm-cutover`](#zdm-cutover) | `zdmcli migrate database` (no `-eval`) |
| 7 | Heterogeneous (non-Oracle) migration / GoldenGate | [`#heterogeneous`](#heterogeneous) | Gateway/HS load + GoldenGate replicat + cutover |
| 8 | Drop a clone PDB (rollback / teardown) | [`#pdb-clone`](#pdb-clone) | `DROP PLUGGABLE DATABASE ... INCLUDING DATAFILES` |
| 9 | Non-prod data masking by hand + NONPROD marker | [`#mask`](#mask) | register marker, `mask_preview` → `mask_apply` |

---

<a id="clone-db"></a>
## 1. RMAN DUPLICATE database clone — TIER 3

**Anchor:** `#clone-db` · **task-id:** `clone-db`

### When it applies
Stand up a **full copy of a database** (whole CDB, or a PDB subset on 19c/23ai) on an
**auxiliary instance** — for a refreshable lower environment, a reporting copy, or a
migration staging DB. Two forms:
- **Active duplicate** (`FROM ACTIVE DATABASE`) — copies live datafiles over the network from
  the source/standby; no pre-existing backup needed but loads the source/network.
- **Backup-based duplicate** — restores from existing RMAN backups reachable by the auxiliary;
  zero load on the live source.

> The T2 wrapper does **not** run DUPLICATE. `sql/clone_db_precheck.sql` (T1) gates ARCHIVELOG
> mode and reports identity / datafile footprint / last backup / PDB scope — run it first.

### Pre-flight (plus universal list)
- [ ] Run `sql/clone_db_precheck.sql` via `dba_ai_conn`. Source MUST be ARCHIVELOG (exit 3
      otherwise). Record source `DBID`, `platform_name`, datafile footprint, last backup time.
- [ ] **Auxiliary instance prepared**: `ORACLE_HOME` at the **same patch level** and **same
      endianness** as source; an `init<AUX_SID>.ora` with at least `DB_NAME`, `DB_UNIQUE_NAME`,
      `DB_DOMAIN`, memory params, and the `*_CONVERT` params (below); password file created;
      static listener entry + `tnsnames` alias for the auxiliary; instance `STARTUP NOMOUNT`.
- [ ] **Connectivity**: from the auxiliary host, `tnsping` the source; the auxiliary connection
      uses a wallet alias. For active duplicate, redo transport ports are open.
- [ ] **TDE**: if source has encrypted tablespaces, copy the source keystore to the auxiliary
      and set `WALLET_ROOT`/`TDE_CONFIGURATION` (or `ENCRYPTION_WALLET_LOCATION` on 19c) before
      DUPLICATE; otherwise encrypted datafiles will not open.
- [ ] Approval token. Gate: `require_approval_token cloning clone-db ...#clone-db`.

### Read-only verification BEFORE acting (safe)
```sql
-- via dba_ai_conn on the SOURCE (read-only). Or just run sql/clone_db_precheck.sql.
SELECT name, dbid, log_mode, platform_name, open_mode, database_role FROM v$database;
SELECT COUNT(*) datafiles, ROUND(SUM(bytes)/1024/1024/1024,1) gb FROM v$datafile;
SELECT name, open_mode FROM v$pdbs;                                   -- PDB scope (CDB)
SELECT MAX(completion_time) last_backup FROM v$backup_set;            -- backup-based readiness
```
```rman
# Backup-based: confirm the auxiliary can SEE the backups it will restore from.
rman target / catalog <wallet_catalog_alias>   # or NOCATALOG; OS/wallet auth only
RESTORE DATABASE PREVIEW SUMMARY;              # lists required backupsets + archived logs
```

### Execution (DESTRUCTIVE to the auxiliary DB — only after token accepted)
> **19c and 23ai: identical DUPLICATE syntax.** On 23ai the source is always a CDB, so DUPLICATE
> clones the CDB (optionally a PDB subset). SYSDBA on the auxiliary is supplied interactively
> (the auxiliary connection in RMAN is privileged).

```rman
# On the AUXILIARY host, with init<AUX_SID>.ora in place and instance NOMOUNT:
sqlplus / as sysdba
STARTUP NOMOUNT;                                # auxiliary at NOMOUNT
EXIT;

# Form A — ACTIVE duplicate (copies live files; no backup needed):
rman target sys@<SOURCE_ALIAS> auxiliary sys@<AUX_ALIAS>   # both creds from the wallet
RUN {
  ALLOCATE CHANNEL c1 DEVICE TYPE DISK;
  ALLOCATE AUXILIARY CHANNEL a1 DEVICE TYPE DISK;
  DUPLICATE DATABASE TO <AUX_DB_NAME>
    FROM ACTIVE DATABASE
    USING BACKUPSET                              # 12c+; section-size/compression aware
    DB_FILE_NAME_CONVERT '/u01/oradata/SRC','/u01/oradata/AUX'   # Win: 'D:\..\SRC','E:\..\AUX'
    LOG_FILE_NAME_CONVERT '/u01/oradata/SRC','/u01/oradata/AUX'
    NOFILENAMECHECK;                             # required if paths overlap source layout
}

# Form B — BACKUP-BASED duplicate (auxiliary restores from existing backups; no source load):
rman auxiliary sys@<AUX_ALIAS> catalog <wallet_catalog_alias>   # backups reachable by auxiliary
RUN {
  SET UNTIL TIME "TO_DATE('2026-06-05 02:00:00','YYYY-MM-DD HH24:MI:SS')";   # optional PITR-to point
  DUPLICATE DATABASE <SOURCE_DB_NAME> TO <AUX_DB_NAME>
    DB_FILE_NAME_CONVERT '/u01/oradata/SRC','/u01/oradata/AUX'
    LOG_FILE_NAME_CONVERT '/u01/oradata/SRC','/u01/oradata/AUX'
    NOFILENAMECHECK;
}

# PDB subset (CDB; 19c & 23ai) — clone only specific PDBs:
#   DUPLICATE DATABASE TO <AUX_DB_NAME> FROM ACTIVE DATABASE
#     PLUGGABLE DATABASE <PDB1>, <PDB2> ... ;
```
RMAN auto-restores the controlfile, restores/copies datafiles, recovers, gives the clone a
new `DBID`, and `OPEN RESETLOGS` the auxiliary. No manual OPEN needed.

### Diagnostics (when DUPLICATE fails mid-way)
- **ORA-19505 / ORA-19625 / RMAN-05501** (file in use / cannot find) → wrong `*_CONVERT` paths,
  missing `NOFILENAMECHECK`, or stale files from a prior attempt in the target dir. Clean the
  target datafile dir and re-run; DUPLICATE recreates everything.
- **RMAN-06136 / ORA-12xxx** connecting to auxiliary → password file / static listener
  registration / `tnsnames` alias for `<AUX_ALIAS>` wrong. Verify `sqlplus sys@<AUX_ALIAS>`.
- **ORA-28365 (wallet is not open) / ORA-46665** → TDE keystore not present/open on auxiliary;
  copy + open the keystore, then re-run.
- Inspect: auxiliary `alert_<AUX_SID>.log`, RMAN output, `V$RMAN_OUTPUT`, `V$SESSION_LONGOPS`.

### Verification
```sql
-- AS SYSDBA / dba_ai_conn on the CLONE:
SELECT name, dbid, open_mode, database_role, log_mode FROM v$database;     -- new dbid, READ WRITE
SELECT file#, status, name FROM v$datafile;                                -- all ONLINE, AUX paths
SELECT name, open_mode FROM v$pdbs;                                        -- expected PDBs
SELECT * FROM v$recover_file;                                              -- no rows
```
- [ ] App/data spot-check on the clone. [ ] `log_event cloning clone-db T3 false ok dbid=<new> ...`.

### Rollback / abort guidance
- **The auxiliary/clone is disposable.** To abort: on the auxiliary, `SHUTDOWN ABORT;`, delete
  its datafiles/controlfiles/redo, and re-run DUPLICATE cleanly. The **source is untouched**.
- A failed active duplicate may have left the source with extra archived logs / a spawned
  process — confirm source is healthy (`v$session`, FRA usage) and reclaim logs via the
  backup-and-recovery skill's `crosscheck_delete`.
- Never `OPEN RESETLOGS` the source by mistake — the clone, not the source, is the one that
  gets a new incarnation.

---

<a id="snapshot-clone"></a>
## 2. Snapshot / storage-based clone mount — TIER 3

**Anchor:** `#snapshot-clone` · **task-id:** `snapshot-clone`

### When it applies
Mount a **storage snapshot** (ASM, NFS appliance, or array LUN snapshot/clone) of an OPEN
database — taken with the DB in **hot-backup mode** by `scripts/snapshot_clone.sh` — as a
**new, independent database**: rename it, recover it to consistency, and `OPEN RESETLOGS`.
The T2 wrapper handles the reversible `BEGIN/END BACKUP` + storage hook (provision). **Mounting
the snapshot as a live DB is the destructive T3 step here.**

### Pre-flight (plus universal list)
- [ ] The snapshot was taken **between** `ALTER DATABASE BEGIN BACKUP` and `END BACKUP`
      (or is a crash-consistent storage snapshot of all datafiles + a current controlfile copy)
      and the **archived logs spanning the BEGIN/END window** are captured with it.
      `sql/snapshot_clone_readiness.sql` reports hot-backup state and datafile readiness.
- [ ] Target host/mount has the snapshot LUNs/exports presented; **same endianness & patch
      level** as source. New `DB_UNIQUE_NAME` chosen so it cannot collide with prod.
- [ ] TDE keystore copied if the source is encrypted.
- [ ] Approval token. Gate: `require_approval_token cloning snapshot-clone ...#snapshot-clone`.

### Read-only verification BEFORE acting (safe)
```sql
-- on the SOURCE via dba_ai_conn:
SELECT status, COUNT(*) FROM v$backup GROUP BY status;       -- none ACTIVE after END BACKUP
SELECT name, platform_name, controlfile_type FROM v$database;
-- range of redo to apply over the snapshot:
SELECT MIN(first_change#), MAX(next_change#) FROM v$archived_log
 WHERE first_time > SYSDATE-1;
```

### Execution (DESTRUCTIVE — new DB from snapshot — only after token)
> **19c & 23ai identical.** On 23ai the mounted clone is a CDB. SYSDBA supplied interactively.
> Use **`nid`** (DBNEWID) to give the clone a distinct name/DBID so it cannot be confused with
> prod by RMAN/catalog/listener.

```bash
# 1) Present the snapshot copies of datafiles/controlfile/redo to the clone host, then:
sqlplus / as sysdba
STARTUP NOMOUNT PFILE='?/dbs/init<CLONE_SID>.ora';   # pfile points at the snapshot layout
ALTER DATABASE MOUNT;

# 2) Rename files if the snapshot mount path differs from the original layout:
#    ALTER DATABASE RENAME FILE '<old>' TO '<new_on_snapshot_mount>';   (repeat per file)
#    (or RMAN: CATALOG START WITH '<snap_dir>'; SWITCH DATABASE TO COPY;)

# 3) Apply the hot-backup redo to make the snapshot consistent, then open as a NEW incarnation:
RECOVER DATABASE USING BACKUP CONTROLFILE UNTIL CANCEL;   # supply archived logs; CANCEL when done
ALTER DATABASE OPEN RESETLOGS;                            # MANDATORY: new incarnation

# 4) Re-identify the clone so it is unmistakably NOT prod:
SHUTDOWN IMMEDIATE;
# from OS shell:
nid TARGET=/ DBNAME=<CLONE_DB_NAME> SETNAME=YES LOGFILE=/tmp/nid_clone.log   # changes name+dbid
sqlplus / as sysdba
STARTUP MOUNT;
ALTER SYSTEM SET DB_NAME=<CLONE_DB_NAME> SCOPE=SPFILE;    # match the nid change
ALTER DATABASE OPEN RESETLOGS;
```

### Diagnostics
- **ORA-01113 / ORA-01110** (file needs media recovery) → you opened before applying enough
  redo. Re-`MOUNT`, `RECOVER ... UNTIL CANCEL` supplying the missing archived logs.
- **ORA-01207 / control file out of sync** → controlfile snapshot older than datafiles; use
  `USING BACKUP CONTROLFILE` (as above) and recover.
- **ORA-46665 / wallet** → TDE keystore not in place. Check `V$BACKUP`, `V$RECOVER_FILE`,
  `V$ARCHIVED_LOG`, alert log.

### Verification
```sql
SELECT name, dbid, open_mode, database_role FROM v$database;   -- new name & dbid, READ WRITE
SELECT * FROM v$recover_file;                                  -- no rows
SELECT name, open_mode FROM v$pdbs;                            -- expected PDBs (CDB)
```
- [ ] Confirm the clone registered under its **new** name only; prod listener/catalog untouched.
- [ ] `log_event cloning snapshot-clone T3 false ok name=<CLONE_DB_NAME> ...`.

### Rollback / abort guidance
- The clone is disposable: `SHUTDOWN ABORT`, **release/destroy the storage snapshot** at the
  array/ASM/NFS layer, re-take, and retry.
- **Critical**: ensure the **source ended hot-backup mode** — if a previous run left datafiles
  in BEGIN BACKUP, run `scripts/snapshot_clone.sh --action end --execute` (idempotent) on the
  source. A datafile stuck in hot-backup mode generates excess redo and risks issues on source
  instance recovery.
- Never let the clone reuse the prod `DB_NAME`/`DBID` — that is what `nid` prevents.

---

<a id="tts"></a>
## 3. Transportable tablespaces (TTS, same platform) — TIER 3

**Anchor:** `#tts` · **task-id:** `tts`

### When it applies
Move a **self-contained set of tablespaces** from one database to another on the **same
platform/endianness** by copying datafiles and importing only the metadata — far faster than
Data Pump for large data. The T1 check (`sql/tts_check_transport_set.sql`) and the T2
read-only flip (`sql/tts_set_readonly.sql`) prepare the set; **the export + copy + plug-in is
T3**.

### Pre-flight (plus universal list)
- [ ] `sql/tts_check_transport_set.sql` returns **self-contained** (exit 3 otherwise). If not,
      add the missing tablespaces to the set or fix the dependency, then re-check.
- [ ] Source and target are the **same endianness** (`SELECT platform_name FROM v$database;` on
      both; same endian → no CONVERT. Different → use **XTTS** `#xtts`).
- [ ] DIRECTORY objects for the dump exist on source and target; OS file copy path planned.
- [ ] **TDE**: encrypted tablespaces require the keystore/master key to travel; on
      cross-DB plug-in, export the key (`ADMINISTER KEY MANAGEMENT EXPORT ...`) and import on
      target. Full Transportable handles this with `ENCRYPTION_PASSWORD`/`ENCRYPTION_PWD_PROMPT`.
- [ ] Approval token. Gate: `require_approval_token cloning tts ...#tts`.

### Execution (DESTRUCTIVE on source availability + target structure — token required)
> **19c & 23ai identical** dictionary objects and Data Pump transport syntax. On 23ai both ends
> are CDB/PDB — connect Data Pump to the correct PDB.

```sql
-- (1) SOURCE: put the set READ ONLY (export window). Use sql/tts_set_readonly.sql MODE=READONLY.
ALTER TABLESPACE sales_data READ ONLY;
ALTER TABLESPACE sales_idx  READ ONLY;
```
```bash
# (2) SOURCE: export ONLY the transportable metadata (no row data). Wallet auth.
expdp /@dba_ai_conn \
  DIRECTORY=DATA_PUMP_DIR DUMPFILE=tts_sales.dmp LOGFILE=tts_sales_exp.log \
  TRANSPORT_TABLESPACES=SALES_DATA,SALES_IDX \
  TRANSPORT_FULL_CHECK=Y                                  # re-asserts self-containment

# (3) Copy at OS level: the datafiles of SALES_DATA/SALES_IDX  AND  tts_sales.dmp  to the target.
#     (cp/scp/robocopy/asmcmd cp — preserve file ownership/permissions.)

# (4) TARGET: plug in. REMAP as needed; point at the copied datafiles.
impdp /@dba_ai_conn_target \
  DIRECTORY=DATA_PUMP_DIR DUMPFILE=tts_sales.dmp LOGFILE=tts_sales_imp.log \
  TRANSPORT_DATAFILES='/u02/oradata/TGT/sales_data01.dbf','/u02/oradata/TGT/sales_idx01.dbf' \
  REMAP_SCHEMA=SALES:SALES_T                              # optional
```
```sql
-- (5) TARGET: bring the plugged-in tablespaces READ WRITE.
ALTER TABLESPACE sales_data READ WRITE;
ALTER TABLESPACE sales_idx  READ WRITE;
-- (6) SOURCE: ALWAYS restore source access (cleanup path):
ALTER TABLESPACE sales_data READ WRITE;     -- or sql/tts_set_readonly.sql MODE=READWRITE
ALTER TABLESPACE sales_idx  READ WRITE;
```

### Diagnostics
- **ORA-29335 (tablespace not READ ONLY)** → step 1 not done / not effective on every TS in set.
- **ORA-29349 / ORA-39123 (set not self-contained / cannot be transported)** → re-run
  `TRANSPORT_SET_CHECK`; add dependent TS or remove the dependency.
- **ORA-29345 / ORA-19722 (datafile version/block mismatch)** → wrong files copied or
  endianness mismatch (you actually need XTTS). Verify with `sql/endian_platform_check.sql`.
- Inspect the expdp/impdp logs in the DIRECTORY path and `DBA_DATAPUMP_JOBS`.

### Verification
```sql
SELECT tablespace_name, status FROM dba_tablespaces WHERE tablespace_name IN ('SALES_DATA','SALES_IDX');
SELECT COUNT(*) FROM dba_tables WHERE tablespace_name='SALES_DATA';   -- objects present on target
-- source restored to READ WRITE:
SELECT tablespace_name, status FROM dba_tablespaces WHERE status='READ ONLY';   -- expect none left over
```
- [ ] `log_event cloning tts T3 false ok set="SALES_DATA,SALES_IDX" ...`.

### Rollback / abort guidance
- **Source rollback is just** `ALTER TABLESPACE ... READ WRITE` — run it unconditionally in the
  cleanup path even if the export/plug-in failed (else the source stays read-only). This is the
  most common operational miss.
- On the target, a failed plug-in leaves no committed change unless impdp completed; if it
  partially plugged in, drop the tablespaces on the target (`DROP TABLESPACE ... INCLUDING
  CONTENTS AND DATAFILES`) and re-copy/re-plug. The source datafiles were only **read**, never
  modified.

---

<a id="xtts"></a>
## 4. Cross-platform transportable tablespaces (XTTS) — TIER 3

**Anchor:** `#xtts` · **task-id:** `xtts`

### When it applies
Transport tablespaces to a **different platform** (often different endianness) — e.g. AIX/SPARC
(big-endian) → Linux x86-64 (little-endian) — typically as a low-downtime migration. The modern
approach is the **RMAN XTTS incremental backup** method (Oracle-supplied `xttdriver.pl` /
MOS Note 2471245.1) plus a **Full Transportable Export/Import (FTEX)** metadata plug-in, which
shrinks the read-only window to a final incremental. `scripts/xtts_precheck.sh` (T1) runs
self-containment + the endian/convert decision; **the transport + convert is T3**.

### Pre-flight (plus universal list)
- [ ] `scripts/xtts_precheck.sh --tablespaces <CSV> --target-platform "<exact platform_name>"`
      → PASS on self-containment (exit 3 on violation) and a clear CONVERT decision from
      `sql/endian_platform_check.sql`.
- [ ] Source and target `platform_name` recorded; **endianness compared** (same endian → CONVERT
      is a no-op; different → CONVERT/auto-convert-on-restore required — see `#endian-convert`).
- [ ] `COMPATIBLE` on target ≥ source; same or newer release on target (Data Pump is
      forward-only). For FTEX, source `COMPATIBLE >= 12.0`.
- [ ] Staging area sized for full datafile copies + incremental backups; transfer mechanism
      (scp/object store) ready. TDE keystore export planned for encrypted tablespaces.
- [ ] Approval token. Gate: `require_approval_token cloning xtts ...#xtts`.

### Execution — XTTS incremental method (DESTRUCTIVE setup on target — token required)
> **19c & 23ai identical** at the RMAN/Data Pump level. 23ai **reduces the read-only window**
> for cross-platform transport — note the shorter source-cutover window when planning.
> Use the current `xttdriver.pl` for your release (MOS 2471245.1); the manual equivalents below
> show what it automates.

```bash
# Phase 1 — INITIAL (source stays READ WRITE; repeatable to shrink final delta):
#   On SOURCE, create a cross-platform incremental backup of the tablespaces:
rman target /
CONVERT TABLESPACE sales_data, sales_idx
  TO PLATFORM 'Linux x86 64-bit'                          # target platform_name (different endian)
  FORMAT '/stage/xtts/%U';                                # or use backup-set + restore-time convert
#   (xttdriver.pl --backup performs incremental rolling forward over multiple passes.)

# Phase 2 — transfer the converted datafile copies / backupsets to the TARGET staging area.

# Phase 3 — FINAL incremental (short READ-ONLY window on source):
ALTER TABLESPACE sales_data READ ONLY;                    # source, brief window
ALTER TABLESPACE sales_idx  READ ONLY;
#   one last xttdriver.pl --backup, transfer, then --restore on target to roll forward.
```
```bash
# Phase 4 — METADATA plug-in via Full Transportable Export/Import (FTEX):
#   SOURCE (tablespaces READ ONLY): export the transportable metadata for the whole set.
expdp /@dba_ai_conn FULL=Y TRANSPORTABLE=ALWAYS VERSION=12 \
  DIRECTORY=DATA_PUMP_DIR DUMPFILE=ftex_meta.dmp LOGFILE=ftex_exp.log \
  ENCRYPTION_PWD_PROMPT=YES                                # if TDE tablespaces present
#   TARGET: import, pointing at the converted/restored datafiles.
impdp /@dba_ai_conn_target FULL=Y TRANSPORTABLE=ALWAYS \
  DIRECTORY=DATA_PUMP_DIR DUMPFILE=ftex_meta.dmp LOGFILE=ftex_imp.log \
  TRANSPORT_DATAFILES='/u02/oradata/TGT/sales_data01.dbf','/u02/oradata/TGT/sales_idx01.dbf' \
  ENCRYPTION_PWD_PROMPT=YES
```
```sql
-- TARGET: bring tablespaces READ WRITE; SOURCE: restore READ WRITE (cleanup).
ALTER TABLESPACE sales_data READ WRITE;   -- on target
ALTER TABLESPACE sales_idx  READ WRITE;
-- source (rollback/cleanup): ALTER TABLESPACE ... READ WRITE;
```

### Diagnostics
- **ORA-19xxx during CONVERT** → wrong target `platform_name` string (must match
  `V$TRANSPORTABLE_PLATFORM.platform_name` exactly), or insufficient stage space.
- **ORA-39123 / ORA-29345** → endianness/datafile mismatch — the convert/restore step did not run
  on the right files. Re-confirm with `sql/endian_platform_check.sql`.
- **ORA-28365 / TDE** → encrypted-TS transport needs `ENCRYPTION_PWD_PROMPT`/exported key on both
  ends. Inspect `xtt` logs, expdp/impdp logs, `V$TRANSPORTABLE_PLATFORM`, alert logs.

### Verification
```sql
SELECT tablespace_name, status, plugged_in FROM dba_tablespaces JOIN ... ;   -- READ WRITE on target
SELECT platform_name FROM v$database;                                        -- target endianness
SELECT COUNT(*) FROM dba_objects WHERE owner='SALES';                        -- objects present
```
- [ ] Row counts / checksums match source baseline. [ ] `log_event cloning xtts T3 false ok ...`.

### Rollback / abort guidance
- Source tablespaces were only **read** (and put READ ONLY briefly) — **restore READ WRITE** on
  source unconditionally in cleanup; that fully restores the source.
- On the target, drop the plugged-in tablespaces (`INCLUDING CONTENTS AND DATAFILES`) and
  re-run from the last good incremental; XTTS is designed to be re-driven.
- If endianness was misjudged and you skipped CONVERT, the target datafiles are unusable — see
  `#endian-convert` and re-convert; no source impact.

---

<a id="endian-convert"></a>
## 5. Endian conversion (RMAN CONVERT) — TIER 3

**Anchor:** `#endian-convert` · **task-id:** `endian-convert`

### When it applies
Translate datafile **byte order** between big-endian and little-endian platforms during a
cross-platform transport/migration. **Only needed when source and target endianness differ** —
`sql/endian_platform_check.sql` computes the decision. Convert can run **on the source**
(`CONVERT ... TO PLATFORM`) or **on the target** (`CONVERT ... FROM PLATFORM`, or implicitly at
XTTS restore time).

### Pre-flight (plus universal list)
- [ ] `sql/endian_platform_check.sql` shows **different endian** → CONVERT required. If the same
      endian, **skip conversion** (a normal TTS/XTTS plug-in works — converting needlessly
      wastes time/space).
- [ ] Exact target/source `platform_name` strings from `V$TRANSPORTABLE_PLATFORM`.
- [ ] Tablespaces **READ ONLY** before converting (source-side convert) — convert reads a stable
      image. Stage space ≈ size of the datafiles being converted.
- [ ] Approval token. Gate: `require_approval_token cloning endian-convert ...#endian-convert`.

### Execution (token required)
> **19c & 23ai identical** `CONVERT` syntax. CONVERT itself is **abort-safe** (it writes new
> converted copies; it does not modify the input datafiles).

```sql
-- decide direction (read-only):
SELECT d.platform_name AS source_platform, d.endian_format
  FROM v$transportable_platform d JOIN v$database x ON d.platform_name=x.platform_name;
SELECT platform_name, endian_format FROM v$transportable_platform ORDER BY platform_id;
```
```rman
# Option A — convert on SOURCE, producing target-endian copies to ship:
rman target /
CONVERT TABLESPACE sales_data, sales_idx
  TO PLATFORM 'Linux x86 64-bit'
  FORMAT '/stage/convert/%U';

# Option B — convert on TARGET after receiving source-endian datafiles:
rman target /
CONVERT DATAFILE
  '/stage/recv/sales_data01.dbf','/stage/recv/sales_idx01.dbf'
  FROM PLATFORM 'AIX-Based Systems (64-bit)'
  FORMAT '/u02/oradata/TGT/%N_%f.dbf';
```

### Diagnostics
- **RMAN-06136 / ORA-19xxx** → `platform_name` typo (must match the view verbatim, including
  spaces/case), or output FORMAT dir not writable / out of space.
- **No conversion needed** message / endian matches → you do not need this step; transport
  directly.
- Inspect RMAN output, `V$RMAN_OUTPUT`, the FORMAT target directory.

### Verification
- [ ] Converted files exist at the FORMAT location with expected sizes.
- [ ] After plug-in (TTS/XTTS), `dba_tablespaces` show the tablespaces usable READ WRITE and
      object row counts match. [ ] `log_event cloning endian-convert T3 false ok ...`.

### Rollback / abort guidance
- CONVERT is **non-destructive to inputs** — abort simply by deleting the converted output
  copies and re-running. The original datafiles are unchanged.
- If you converted needlessly (same endian), discard the copies and transport the originals.

---

<a id="zdm-cutover"></a>
## 6. ZDM migration to cloud — real cutover — TIER 3

**Anchor:** `#zdm-cutover` · **task-id:** `zdm-cutover`

### When it applies
The **real** Zero Downtime Migration to OCI / cloud — `zdmcli migrate database` **without
`-eval`** — which moves data and performs the **switchover/cutover** to the target. The T2
wrapper `scripts/zdm_precheck.sh` runs **only** `-eval` (non-destructive evaluation) and
**refuses** a non-eval `migrate` verb; the actual migration is here.

### Pre-flight (plus universal list)
- [ ] `scripts/zdm_precheck.sh --zdm-home <H> --rsp <RSP> --source-node <S> --target-node <T>
      --execute` returns an **`-eval` with no FAIL/ERROR phases**. Fix every eval finding first.
- [ ] ZDM service host reachable to source and target; **SSH key-based auth** to both (no
      passwords); SEPS/wallet for DB auth. Response file (`.rsp`) reviewed — method
      (PHYSICAL=Data Guard / LOGICAL=Data Pump+GoldenGate), target details, backup location.
- [ ] Target DB system provisioned in OCI (correct shape, version, patch level, edition,
      character set). For PHYSICAL: same patch level; for LOGICAL: cross-version allowed.
- [ ] **Cutover window** agreed; downstream consumers (apps, replicas, GoldenGate) identified
      for reconciliation post-cutover.
- [ ] Approval token. Gate: `require_approval_token cloning zdm-cutover ...#zdm-cutover`.

### Read-only verification BEFORE acting (safe)
```bash
# Re-confirm the eval is clean immediately before cutover (non-destructive):
$ZDM_HOME/bin/zdmcli migrate database \
  -sourcedb <SRC_DB_UNIQUE_NAME> -sourcenode <SRC_NODE> -targetnode <TGT_NODE> \
  -rsp <RSP_FILE> -sourcesyswallet <WALLET_DIR> \
  -eval                                                  # EVAL ONLY — moves nothing
$ZDM_HOME/bin/zdmcli query job -jobid <ID>               # inspect phases
```

### Execution (DESTRUCTIVE cutover — token required)
> **19c & 23ai** are both supported source releases; `zdmcli` semantics are version-neutral.
> The method (physical/logical) is driven by the response file, transparent to the verb.

```bash
# Start the REAL migration (no -eval). ZDM runs through to (or pauses before) cutover:
$ZDM_HOME/bin/zdmcli migrate database \
  -sourcedb <SRC_DB_UNIQUE_NAME> -sourcenode <SRC_NODE> -targetnode <TGT_NODE> \
  -rsp <RSP_FILE> -sourcesyswallet <WALLET_DIR> \
  -pauseafter ZDM_CONFIGURE_DG_SRC                       # PHYSICAL: pause before switchover
#   (omit -pauseafter, or use the LOGICAL phase name, per your method/response file)

# Monitor until the pause/switchover phase:
$ZDM_HOME/bin/zdmcli query job -jobid <ID>

# When ready in the window, RESUME to perform the switchover/cutover:
$ZDM_HOME/bin/zdmcli resume job -jobid <ID>
$ZDM_HOME/bin/zdmcli query job  -jobid <ID>              # confirm COMPLETED / SWITCHOVER done
```

### Diagnostics
- **eval phase FAIL** → read `zdmcli query job -jobid <ID>` and the ZDM logs under
  `$ZDM_BASE/chkbase/scheduled/` and the per-job log dir; fix the specific phase
  (connectivity, TDE, space, NLS) and re-run eval before resuming.
- **SSH / connectivity** → key-based auth to source/target broken; `ssh -i <key>` test both.
- **PHYSICAL standby not applying** → DG transport/apply error on the target; check
  `V$DATAGUARD_STATUS`, `V$ARCHIVE_DEST_STATUS` on both ends.
- **GoldenGate (LOGICAL) lag** → check GG `info all`, replicat lag before cutover.

### Verification
```sql
-- on the TARGET (now primary) via dba_ai_conn:
SELECT name, open_mode, database_role, db_unique_name FROM v$database;   -- PRIMARY, READ WRITE
SELECT name, open_mode FROM v$pdbs;                                      -- PDBs OPEN
-- (PHYSICAL) confirm no apply gap remained at cutover; (LOGICAL) confirm GG replicat at-zero-lag.
```
- [ ] App connectivity points at the new target; listener/services registered.
- [ ] `log_event cloning zdm-cutover T3 false ok jobid=<ID> ...`.

### Rollback / abort guidance
- **Before cutover/switchover** (job paused) → `zdmcli abort job -jobid <ID>`; the source stays
  primary and live. Clean up the half-built target and re-run.
- **PHYSICAL after switchover** → the old primary becomes a standby; ZDM supports a controlled
  switchback if the window allows — but treat post-cutover rollback as a DR exercise and
  coordinate with the HA/Data Guard skill. Do **not** open the old primary read-write
  independently (split-brain).
- **LOGICAL** → keep the source intact and continue serving from it until the target is verified;
  GoldenGate can be reversed (target→source) for fallback if configured. Never decommission the
  source until verification passes.

---

<a id="heterogeneous"></a>
## 7. Heterogeneous (non-Oracle) migration / GoldenGate — TIER 3

**Anchor:** `#heterogeneous` · **task-id:** `heterogeneous`

### When it applies
Migrate **from or to a non-Oracle database** (PostgreSQL, SQL Server, MySQL, DB2) — initial bulk
load via **Oracle Database Gateway / Heterogeneous Services (HS)** over a DB link, then **near-zero-
downtime sync + cutover via Oracle GoldenGate**. `scripts/heterogeneous_readiness.sh` (T1) proves
the gateway DB link is live (`sql/heterogeneous_gateway_check.sql`); **the data movement +
GoldenGate extract/replicat + cutover is T3**.

### Pre-flight (plus universal list)
- [ ] `scripts/heterogeneous_readiness.sh --dblink <NAME> [--gateway-init <PATH>] [--tns-admin
      <DIR>]` PASSES (DB link exists + live probe; exit 3 / ORA-28500 / ORA-02019 otherwise).
- [ ] Gateway configured: `initdg4*.ora` (`HS_FDS_CONNECT_INFO`, `HS_FDS_TRACE_LEVEL`), ODBC/native
      driver to the foreign DB, listener `SID_DESC` for the gateway agent, `tnsnames` alias, DB
      link using that alias.
- [ ] **Datatype mapping** reviewed (foreign types → Oracle types; NUMBER/precision, CLOB/BLOB,
      booleans, dates/timezones). GoldenGate supported-types verified for both ends.
- [ ] **Supplemental logging** enabled on the change-capture side (`sql/migration_source_readiness.sql`
      reports it for an Oracle source); for non-Oracle sources, enable the equivalent CDC/logging.
- [ ] Approval token. Gate: `require_approval_token cloning heterogeneous ...#heterogeneous`.

### Execution (DESTRUCTIVE to target structure + cutover — token required)
> **19c & 23ai**: Gateway/HS and GoldenGate behave the same; commands below are version-neutral.

```sql
-- (1) INITIAL LOAD over the gateway DB link (into Oracle target via dba_ai_conn):
--     Create target structures first (DDL converted from the foreign schema), then:
INSERT /*+ APPEND */ INTO sales_local SELECT * FROM "public"."sales"@pg_gw;   -- foreign tbl over HS
COMMIT;
-- (large loads: do per-table, in parallel; or use SQL Developer / OGG initial-load).
```
```text
# (2) GoldenGate change sync (run from the GG home on each side):
#     SOURCE (non-Oracle): configure EXTRACT to capture changes after the initial-load SCN/marker.
ggsci> ADD EXTRACT ext_src, TRANLOG, BEGIN NOW
ggsci> ADD EXTTRAIL ./dirdat/es, EXTRACT ext_src
ggsci> START EXTRACT ext_src
#     TARGET (Oracle): configure REPLICAT to apply the trail.
ggsci> ADD REPLICAT rep_tgt, EXTTRAIL ./dirdat/es
ggsci> START REPLICAT rep_tgt
ggsci> INFO ALL                              # confirm EXTRACT/REPLICAT RUNNING, lag → 0
```
```text
# (3) CUTOVER (in the window, when REPLICAT lag = 0):
#     - Quiesce the source app (stop writes), let REPLICAT drain to zero lag.
ggsci> SEND REPLICAT rep_tgt, STATUS         # confirm at-rest / zero lag
#     - Repoint the application connection to the Oracle target; verify; STOP GG.
ggsci> STOP REPLICAT rep_tgt
ggsci> STOP EXTRACT ext_src
```

### Diagnostics
- **ORA-28500 (connection to non-Oracle failed) / ORA-02019** → gateway `initdg4*.ora`
  `HS_FDS_CONNECT_INFO`, driver, or listener `SID_DESC` wrong; foreign DB unreachable. Check
  the gateway agent log and `HS_FDS_TRACE_LEVEL` trace.
- **Datatype / ORA-00997 / conversion errors** on the link → mapping issue; cast explicitly or
  stage via a compatible intermediate type.
- **GoldenGate ABENDED replicat** → check `ggserr.log`, the discard file, and report file;
  common causes are unsupported type, missing supplemental logging, or target constraint.

### Verification
```sql
SELECT COUNT(*) FROM sales_local;            -- matches source row count at cutover
-- spot-check key business totals against the source system before/after cutover.
```
- [ ] App points at Oracle target; foreign source quiesced. [ ] `log_event cloning heterogeneous
      T3 false ok dblink=<NAME> ...`.

### Rollback / abort guidance
- **Before cutover** the foreign source remains authoritative and live — abort by stopping
  GoldenGate and discarding the Oracle target structures; no source impact.
- **After cutover**, fallback means reversing direction (Oracle→foreign) which requires a
  pre-built reverse GoldenGate config; otherwise keep the source quiesced-but-intact until the
  target is fully verified, and re-cut only after fixing the issue. Do not decommission the
  source until verification passes.

---

<a id="pdb-clone"></a>
## 8. Drop a clone PDB (rollback / teardown) — TIER 3

**Anchor:** `#pdb-clone` · **task-id:** `pdb-clone`

### When it applies
Remove a **clone PDB** created by `scripts/pdb_clone_refresh.sh` (`sql/pdb_clone.sql`) — the
documented **rollback** for a PDB clone/refresh, and the teardown for an ephemeral non-prod PDB.
`DROP PLUGGABLE DATABASE ... INCLUDING DATAFILES` **deletes the datafiles and is irreversible** —
hence T3.

### Pre-flight (plus universal list)
- [ ] **Triple-confirm the PDB name** and that it is a **clone / non-prod** PDB, not a real
      workload. `sql/pdb_drop.sql` enforces a name-pattern guard (`_TEST|_DEV|_QA|_STAGE|_CLONE|
      _TMP|_REFRESH$`) — overriding it with `FORCE_DROP=YES` is the dangerous path; avoid unless
      certain.
- [ ] Confirm nothing of value lives only in this clone (it is a copy; the source is authoritative).
- [ ] Approval token. Gate: `require_approval_token cloning pdb-clone ...#pdb-clone`.

### Read-only verification BEFORE acting (safe)
```sql
-- via dba_ai_conn: confirm identity & that it is a clone/refreshable, not prod.
SELECT name, open_mode, restricted FROM v$pdbs WHERE UPPER(name)=UPPER('<TGT_PDB>');
SELECT pdb_name, refresh_mode, status FROM dba_pdbs WHERE UPPER(pdb_name)=UPPER('<TGT_PDB>');
```

### Execution (DESTRUCTIVE — deletes datafiles — token required)
> **19c & 23ai identical.** Runs `sql/pdb_drop.sql` (which itself refuses non-clone names unless
> `FORCE_DROP=YES`). Operator drives it by hand after the token is accepted:
```bash
. "$(dirname "$0")/../../_common/scripts/lib.sh"
require_approval_token cloning pdb-clone \
  ".claude/skills/oracle-dba/cloning-refresh-migration/references/runbooks.md#pdb-clone" \
  "$ODB_APPROVAL_TOKEN"            # rc=0 only with a real ticket
# then, via dba_ai_conn:
#   connect_db cloning pdb-drop "DEFINE TGT_PDB=<TGT_PDB> DEFINE FORCE_DROP=NO @sql/pdb_drop.sql"
```
Equivalent raw SQL the script issues (AS the privileged connection that can DROP a PDB):
```sql
ALTER PLUGGABLE DATABASE "<TGT_PDB>" CLOSE IMMEDIATE;
DROP PLUGGABLE DATABASE "<TGT_PDB>" INCLUDING DATAFILES;
```

### Diagnostics
- **ORA-65020 (PDB already closed)** → harmless; proceed to DROP.
- **ORA-65025 / ORA-65179 (PDB not closed on all instances / dependent objects)** → close on
  every RAC instance first; resolve dependents.
- **`-20170` from `pdb_drop.sql`** → the name does not match the clone pattern (safety guard).
  Re-verify you truly mean this PDB; only then `FORCE_DROP=YES`.

### Verification
```sql
SELECT COUNT(*) FROM dba_pdbs WHERE UPPER(pdb_name)=UPPER('<TGT_PDB>');   -- expect 0
```
- [ ] Datafile directory for the dropped PDB reclaimed. [ ] `log_event cloning pdb-clone T3 false
      ok pdb=<TGT_PDB> ...`.

### Rollback / abort guidance
- The drop is **irreversible** (datafiles deleted). "Rollback" = **re-create the clone** with
  `scripts/pdb_clone_refresh.sh --op create ...` from the still-intact source.
- If you must keep the data, do **not** drop — `UNPLUG` instead
  (`ALTER PLUGGABLE DATABASE "<TGT_PDB>" UNPLUG INTO '<xml>'`) and keep the datafiles.

---

<a id="mask"></a>
## 9. Non-prod data masking by hand + NONPROD marker — TIER 3 (operator-driven)

**Anchor:** `#mask` · **task-id:** `mask`

### When it applies
Run the **non-prod data masking / subsetting** plan by hand (without the
`scripts/data_mask_subset.{sh,ps1}` wrapper), or perform the **one-time NONPROD marker
registration** that the masking SQL requires. Masking is **irreversible PII destruction** — even
though it is confined to non-prod, the manual path is documented here so the layered guards are
never bypassed. (The wrapper itself is T2; doing it by hand earns the runbook treatment.)

### Pre-flight (plus universal list)
- [ ] **You are certain the target is non-prod.** `sql/mask_apply.sql` enforces three independent
      gates: (1) **unconditional** refusal of a `%PROD%`/`%PRD%` `DB_UNIQUE_NAME` (no override),
      (2) a recognised non-prod `ENV_TAG` **AND** a registered NONPROD marker, (3)
      `CONFIRM_APPLY=APPLY` before COMMIT. Do not attempt to defeat any of them.
- [ ] The `ODB_MASK_RULES` rule table exists and the `RULESET` rows are correct (preview shows
      the intended columns/tables/techniques). See the table DDL in the header of `sql/mask_apply.sql`.
- [ ] Approval token. Gate: `require_approval_token cloning mask ...#mask`.

### Step A — register the NONPROD marker (ONCE per verified non-prod DB)
> Run only after confirming, out of band, that this database is genuinely non-prod. The marker
> is what lets masking proceed; never register it on prod.
```sql
-- via dba_ai_conn on the NON-PROD database (CDB or PDB scope as appropriate):
BEGIN
  EXECUTE IMMEDIATE q'[
    BEGIN
      -- store the marker that sql/mask_apply.sql reads from DATABASE_PROPERTIES
      DBMS_PDB.SET_DATABASE_PROPERTY('ODB_NONPROD_MARKER','NONPROD');  -- PDB scope
    EXCEPTION WHEN OTHERS THEN NULL; END;]';
END;
/
-- (If DBMS_PDB.SET_DATABASE_PROPERTY is not used in your config, set the property via your
--  provisioning automation so DATABASE_PROPERTIES.property_name='ODB_NONPROD_MARKER' = 'NONPROD'.)
SELECT property_value FROM database_properties WHERE property_name='ODB_NONPROD_MARKER';  -- 'NONPROD'
```

### Step B — preview (read-only, safe)
```sql
-- changes nothing; reports the plan + guard evaluation:
--   connect_db cloning mask-preview "DEFINE RULESET=NONPROD_DEFAULT DEFINE ENV_TAG=TEST @sql/mask_preview.sql"
```

### Step C — apply (DESTRUCTIVE to PII — token + CONFIRM_APPLY required)
```sql
-- Only the literal CONFIRM_APPLY=APPLY commits; any other value runs the rules then ROLLS BACK.
--   connect_db cloning mask-apply \
--     "DEFINE RULESET=NONPROD_DEFAULT DEFINE ENV_TAG=TEST DEFINE CONFIRM_APPLY=APPLY @sql/mask_apply.sql"
```
> **19c & 23ai identical** PL/SQL (`STANDARD_HASH` available on both EE). A 23ai-only datatype
> column (native BOOLEAN/JSON/VECTOR) can be a mask target on 23ai but must use a compatible
> technique (e.g. NULLIFY) — there is no 19c equivalent.

### Diagnostics
- **`-20160`** → DB_UNIQUE_NAME looks like prod (unconditional refusal). You are pointed at the
  wrong DB. Stop.
- **`-20162`** → `ENV_TAG` not in `TEST/DEV/QA/STAGE/NONPROD`.
- **`-20163`** → NONPROD marker not registered — do Step A on a **verified** non-prod DB first.
- A non-`APPLY` `CONFIRM_APPLY` prints "rows that WOULD be affected ... ROLLED BACK" — that is the
  safe default, not an error.

### Verification
```sql
-- re-run the preview; converged rules show ~0 rows still matching the PII predicate.
--   connect_db cloning mask-preview "DEFINE RULESET=NONPROD_DEFAULT DEFINE ENV_TAG=TEST @sql/mask_preview.sql"
```
- [ ] Spot-check that masked columns no longer contain real PII. [ ] `log_event cloning mask T3
      false ok ruleset=<R> ...`.

### Rollback / abort guidance
- Masking is **deliberately one-way** (PII must not be recoverable). There is **no in-place undo**.
- "Rollback" = **re-refresh the non-prod environment from source** (`scripts/testdev_refresh.sh`
  or `scripts/pdb_clone_refresh.sh` / `scripts/schema_refresh.sh`), then re-mask. Until you
  re-refresh, the masked data is the only data — confirm the ruleset before COMMIT.

---

> **Reminder:** none of the above self-executes. Print the relevant section, complete pre-flight,
> obtain and pass a real change ticket via `require_approval_token` / `Require-ApprovalToken`,
> then run the commands by hand. See `references/version-notes.md` for 19c-vs-23ai deltas and
> `SKILL.md` for the full scope & risk map.
