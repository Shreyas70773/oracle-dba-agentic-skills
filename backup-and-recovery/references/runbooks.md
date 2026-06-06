# Oracle DBA - Backup & Recovery: TIER-3 Recovery Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / RECOVERY / HA / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these recoveries. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not restore, do not recover.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`** (recovery genuinely needs SYSDBA for
  `STARTUP MOUNT`, `ALTER DATABASE`, etc.). When SYSDBA is required, the operator
  supplies that privileged connection **interactively** — it is never the default
  and never auto-executed.
- **RMAN** connects to the target with **OS / wallet authentication only**
  (`rman target / catalog <catalog_alias>` where the catalog credential lives in
  the wallet). **NEVER** put `sys/password@db` on the RMAN command line. If a
  recovery catalog is used, its credential resolves from the Oracle Wallet via an
  alias — never a literal password.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<CDB_NAME>` are values you
  substitute, not secrets.
- **Logging**: when an operator drives one of these procedures from a wrapper, log
  each significant event with `log_event recovery <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/recovery/recovery.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/recovery/recovery.log`
- **Approval gate (every section)**. Before any destructive step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token recovery <task-id> \
    ".claude/skills/oracle-dba/backup-and-recovery/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill recovery -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/backup-and-recovery/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are
  called out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with stakeholders.
2. [ ] **Incident understood**: you know *what* is lost/corrupt and *to what point*
       you must recover. Do not start recovery on a guess.
3. [ ] **Backups verified to exist and be valid** for the required window
       (see the `LIST` / `RESTORE ... PREVIEW` / `VALIDATE` steps in each section).
4. [ ] **Free space** confirmed for restore destination, FRA / `db_recovery_file_dest`,
       archive log destination, and any auxiliary/scratch area. Restores can need
       100%+ of datafile size plus archived redo.
5. [ ] **Current state captured for rollback**: note current SCN/time, take a fresh
       controlfile autobackup, snapshot spfile/pfile, and (if feasible) an OS-level
       copy of current datafiles/controlfiles before overwriting anything.
6. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB`,
       PDB name, host. Recovering the wrong DB is the classic catastrophe.
7. [ ] **Data Guard awareness**: if a standby exists, decide whether to recover
       primary or fail over (see the DR section). Recovering the primary while a
       standby is also applying can diverge the configuration — coordinate first.
8. [ ] **Multitenant**: identify whether the object lives in the **CDB root** or a
       **PDB**. 19c+ is CDB-by-default; 23ai is CDB-only (no non-CDB). PDB-scoped
       commands differ from whole-CDB commands — pick the correct scope.
9. [ ] **Communication**: declare the maintenance start, and have the rollback/abort
       plan from this section open in front of you.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | RMAN/SQL focus |
|---|---------|--------|----------------|
| 1 | Point-in-time recovery (DB-level PITR) | [`#pitr`](#pitr) | `RMAN ... UNTIL TIME/SCN/SEQUENCE` |
| 2 | Table-level recovery | [`#table-recover`](#table-recover) | `RECOVER TABLE` |
| 3 | Complete database recovery after media failure | [`#media-recover`](#media-recover) | `RESTORE`/`RECOVER DATABASE` |
| 4 | Block media recovery | [`#block-recover`](#block-recover) | `RECOVER ... BLOCK` |
| 5 | Tablespace point-in-time recovery | [`#tspitr`](#tspitr) | `RECOVER TABLESPACE ... UNTIL` |
| 6 | Disaster recovery restore (alternate host / DR) | [`#dr-restore`](#dr-restore) | restore to new host; DG failover |
| 7 | Cross-platform backup / restore | [`#xplatform`](#xplatform) | `CONVERT`, endianness |
| 8 | Recovery testing / DR drill | [`#dr-drill`](#dr-drill) | `RESTORE ... VALIDATE/PREVIEW` |

---

<a id="pitr"></a>
## 1. Point-in-time recovery (DB-level PITR) — TIER 3

**Anchor:** `#pitr` · **task-id:** `db-pitr`

### When it applies
Recover the **whole database** back to a specific past point — a time, an SCN, or a
log sequence — typically after a logical error (bad batch job, erroneous bulk DML/DDL,
truncate) that you must "undo" across the database. PITR **discards all changes after
the target point** and requires `OPEN RESETLOGS`, starting a new incarnation.
> If only a few tables are affected, prefer **Table-level recovery** (§2) or
> **Flashback** — they are far less disruptive than rewinding the entire DB.

### Pre-flight checklist (in addition to the universal list)
- [ ] You have an **exact target**: a timestamp (with timezone/format clarity), an
      SCN, or a sequence#. Confirm against `V$LOG_HISTORY` / app evidence.
- [ ] Backups + archived redo covering from the last backup **through** the target
      point exist (verify with `RESTORE DATABASE PREVIEW` / `LIST BACKUP`).
- [ ] Everyone understands data after the target time **will be lost** and the
      database will get a **new incarnation** (downstream replicas/Data Guard,
      GoldenGate, etc. must be reconciled afterwards).
- [ ] Standby coordination done (PITR on primary invalidates the standby unless it
      is rebuilt/flashed back to the same incarnation).
- [ ] Approval token in hand. Gate with `require_approval_token recovery db-pitr ...#pitr`.

### Determine / verify the target (read-only, safe)
```sql
-- via dba_ai_conn (read-only). Find candidate SCN/time around the bad event.
ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';
SELECT CURRENT_SCN FROM v$database;
SELECT sequence#, first_time, next_time, first_change#, next_change#
  FROM v$log_history ORDER BY first_time DESC FETCH FIRST 20 ROWS ONLY;  -- 19c & 23ai
-- map a wall-clock time to an SCN:
SELECT TIMESTAMP_TO_SCN(TO_TIMESTAMP('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')) AS scn FROM dual;
```

### Verify backups BEFORE touching anything (read-only, safe)
```rman
rman target /            # OS/wallet auth; add: catalog <wallet_catalog_alias> if cataloged
RUN {
  -- pick ONE target form; SET UNTIL is non-destructive at PREVIEW stage
  SET UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')";
  RESTORE DATABASE PREVIEW SUMMARY;   -- confirms required backupsets + archivelogs exist
}
```

### Execution (DESTRUCTIVE — only after token accepted)
> 19c and 23ai: **identical** RMAN syntax. SQLcl `dba_ai_conn` is fine for the
> read-only target lookups above; the `STARTUP`/`OPEN RESETLOGS` steps need
> **SYSDBA** supplied interactively by the operator.

```rman
rman target /            # + catalog <wallet_catalog_alias> if using a recovery catalog
STARTUP MOUNT;           # if instance is up, first: SHUTDOWN IMMEDIATE; then STARTUP MOUNT;

RUN {
  -- Choose exactly ONE of the three UNTIL targets:
  SET UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')";   -- (a) by time
  -- SET UNTIL SCN 12345678;                                                 -- (b) by SCN
  -- SET UNTIL SEQUENCE 4567 THREAD 1;                                       -- (c) by log sequence

  RESTORE DATABASE;
  RECOVER DATABASE;
}

ALTER DATABASE OPEN RESETLOGS;       -- new incarnation; mandatory after incomplete recovery
```

#### Multitenant note (PDB-level PITR — 19c & 23ai)
A single PDB can be PITR'd without affecting the rest of the CDB:
```rman
rman target /
RECOVER PLUGGABLE DATABASE <PDB_NAME>
  UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')"
  AUXILIARY DESTINATION '/u01/app/oracle/aux_pitr';   -- Windows: 'D:\oracle\aux_pitr'
-- then:
ALTER PLUGGABLE DATABASE <PDB_NAME> OPEN RESETLOGS;
```
> **23ai delta:** PDB-level PITR is more self-contained and the auxiliary instance
> handling is more automatic; the command form above is unchanged. Record exact
> behaviour observed in `version-notes.md`.

### Verification
```sql
-- SYSDBA / dba_ai_conn read-only checks
SELECT open_mode, database_role FROM v$database;          -- expect READ WRITE
SELECT incarnation#, status, resetlogs_time FROM v$database_incarnation ORDER BY incarnation#;  -- new CURRENT incarnation
SELECT name, open_mode FROM v$pdbs;                        -- PDBs OPEN where expected
```
- [ ] Application/data spot-check confirms the bad change is gone and good data is present.
- [ ] `log_event recovery db-pitr T3 false ok ...` recorded; metric for downtime emitted.

### Rollback / abort guidance
- **Before `OPEN RESETLOGS`** the DB is still at MOUNT and recoverable forward — you
  can re-run `RECOVER DATABASE` to a *later* target, or abandon and restore the
  pre-recovery OS copy / controlfile snapshot taken in pre-flight.
- **After `OPEN RESETLOGS`** the discarded changes are gone. To "undo" the PITR you
  must restore from the pre-recovery backup and recover to the original later point
  (RMAN supports navigating incarnations: `RESET DATABASE TO INCARNATION <n>;` then
  restore/recover). This is why pre-flight step 5 (capture current state) is
  mandatory.
- If recovery errors mid-way: do **not** force `OPEN RESETLOGS`. Diagnose (missing
  archivelog? wrong SCN?), fix the input, re-run from `RESTORE`/`RECOVER`.

---

<a id="table-recover"></a>
## 2. Table-level recovery (`RECOVER TABLE`) — TIER 3

**Anchor:** `#table-recover` · **task-id:** `table-recover`

### When it applies
Recover **one or a few tables / table partitions** to a past point without rewinding
the whole database. RMAN builds a temporary **auxiliary instance**, restores the
needed tablespaces there, exports the table at the target point, and imports it back
(optionally renamed). Far less disruptive than DB PITR or TSPITR.
> Try **Flashback Table** / **Flashback Query** first if undo still has the data —
> it is online and instantaneous. Use `RECOVER TABLE` when the target point is
> beyond undo retention but within backup coverage.

### Pre-flight checklist (plus universal list)
- [ ] Target time/SCN identified (same lookups as §1).
- [ ] Backups of **SYSTEM, SYSAUX, UNDO and the table's tablespace** exist for the
      target point (verify with `RESTORE ... PREVIEW` for those tablespaces).
- [ ] **Auxiliary destination** path exists with enough free space to hold the
      restored tablespaces (can be large). Default disk/FRA has headroom.
- [ ] Decide: import in place (overwrite) or `REMAP TABLE` to a new name to review
      first (safer — recommended).
- [ ] Approval token. Gate: `require_approval_token recovery table-recover ...#table-recover`.

### Execution (DESTRUCTIVE to the target table if not remapped — token required)
> 19c and 23ai: same `RECOVER TABLE` syntax. SYSDBA not strictly needed for
> `RECOVER TABLE` itself; RMAN `target /` (OS/wallet auth) is sufficient.

```rman
rman target /            # + catalog <wallet_catalog_alias> if cataloged

-- Recommended SAFE form: bring the old version back under a NEW name to inspect first.
RECOVER TABLE <OWNER>.<TABLE_NAME>
  UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')"
  AUXILIARY DESTINATION '/u01/app/oracle/aux_tbl'     -- Windows: 'D:\oracle\aux_tbl'
  REMAP TABLE <OWNER>.<TABLE_NAME>:<TABLE_NAME>_RECOV;

-- Partition example:
-- RECOVER TABLE <OWNER>.<TABLE>:<PART1>,<OWNER>.<TABLE>:<PART2>
--   UNTIL SCN 12345678 AUXILIARY DESTINATION '/u01/app/oracle/aux_tbl';

-- In-place overwrite form (DESTRUCTIVE to current table — only if intended):
-- RECOVER TABLE <OWNER>.<TABLE_NAME>
--   UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')"
--   AUXILIARY DESTINATION '/u01/app/oracle/aux_tbl';
```

#### Multitenant note
For a table inside a PDB, set the PDB scope. In 19c/23ai you can target the PDB via
the connection (`rman target / ... ` after `ALTER SESSION SET CONTAINER`), or use the
`OF PLUGGABLE DATABASE` qualifier where supported. Verify against your patch level.
> **23ai delta:** larger default `RECOVER TABLE` improvements and clearer auxiliary
> cleanup; syntax unchanged. Note observed behaviour in `version-notes.md`.

### Verification
```sql
-- via dba_ai_conn (read-only)
SELECT COUNT(*) FROM <OWNER>.<TABLE_NAME>_RECOV;   -- if remapped: review recovered rows
-- compare against current table, then swap/merge under change control if correct.
SELECT object_name, status FROM dba_objects
 WHERE owner='<OWNER>' AND object_name IN ('<TABLE_NAME>','<TABLE_NAME>_RECOV');
```
- [ ] Recovered data validated by data owner before any swap/overwrite.
- [ ] Auxiliary destination cleaned up (RMAN removes it automatically on success;
      verify the path is empty).
- [ ] `log_event recovery table-recover T3 false ok ...`.

### Rollback / abort guidance
- With the **`REMAP TABLE`** approach there is **no risk to the live table** — if the
  recovered copy is wrong, just `DROP TABLE <TABLE_NAME>_RECOV` and retry with a
  different target time/SCN. This is the strongly preferred path.
- If you used the in-place overwrite form and it is wrong, the original (pre-recovery)
  table is gone; restore relies on the pre-flight OS/export snapshot or a fresh
  `RECOVER TABLE` to a better point.
- If the auxiliary instance fails to start: check space/permissions on the auxiliary
  destination and the temp instance's memory; nothing in the source DB is changed
  until the import step, so aborting early is safe.

---

<a id="media-recover"></a>
## 3. Complete database recovery after media failure — TIER 3

**Anchor:** `#media-recover` · **task-id:** `media-recover`

### When it applies
Physical media loss/corruption of datafiles, a controlfile, or the SPFILE — restore
from backup and roll **forward to the present** using archived + online redo (this is
**complete** recovery: no data loss, **`OPEN`** without resetlogs when only datafiles
were restored and all redo is available). Scope ranges from a single datafile (can be
online if DB is up) to the whole database (DB down).

### Pre-flight checklist (plus universal list)
- [ ] Identify exactly **what media is lost**: which datafile(s) / tablespace /
      controlfile / spfile. Query `V$DATAFILE`, `V$RECOVER_FILE`, alert log.
- [ ] Confirm the **storage fault is fixed/replaced** (recovering onto the same bad
      disk just fails again). New paths ready if relocating.
- [ ] Backups + **all archived redo since the backup** are present and valid
      (`RESTORE ... PREVIEW`). For controlfile loss, locate the **controlfile
      autobackup**.
- [ ] Decide online (single datafile, DB open) vs offline (datafile in SYSTEM/UNDO,
      or whole DB) recovery.
- [ ] Approval token. Gate: `require_approval_token recovery media-recover ...#media-recover`.

### Assess (read-only, safe)
```sql
-- dba_ai_conn read-only
SELECT file#, error, online_status, change#, time FROM v$recover_file;          -- files needing recovery
SELECT file#, name, status FROM v$datafile WHERE status NOT IN ('ONLINE','SYSTEM');
SELECT * FROM v$recovery_log;     -- archived logs RMAN/SQL will need
```

### Execution paths (DESTRUCTIVE/overwriting — token required; SYSDBA for DB-level)

**A) Single datafile / tablespace, database OPEN (least disruptive):**
```sql
-- AS SYSDBA (interactive)
ALTER DATABASE DATAFILE '<path-or-file#>' OFFLINE;
```
```rman
rman target /
RUN {
  RESTORE DATAFILE <file#>;        # or:  RESTORE TABLESPACE <name>;
  RECOVER DATAFILE <file#>;        # or:  RECOVER TABLESPACE <name>;
}
```
```sql
ALTER DATABASE DATAFILE '<path-or-file#>' ONLINE;   -- back in service, complete recovery
```

**B) Whole database (DB down / critical file lost):**
```rman
rman target /
STARTUP MOUNT;                     # AS SYSDBA semantics via RMAN
RESTORE DATABASE;
RECOVER DATABASE;                  # rolls forward applying ALL available redo
ALTER DATABASE OPEN;               # NO resetlogs needed for complete recovery
```

**C) Lost controlfile (restore from autobackup):**
```rman
rman target /
STARTUP NOMOUNT;
RESTORE CONTROLFILE FROM AUTOBACKUP;     # needs DBID if not cataloged: SET DBID <dbid>; first
ALTER DATABASE MOUNT;
RESTORE DATABASE;        # if datafiles also lost; else skip
RECOVER DATABASE;
ALTER DATABASE OPEN RESETLOGS;           # resetlogs REQUIRED after controlfile restore
```

**D) Lost SPFILE (restore from autobackup):**
```rman
rman target /
SET DBID <dbid>;
STARTUP NOMOUNT;                          # starts with a dummy parameter file
RESTORE SPFILE FROM AUTOBACKUP;
STARTUP FORCE NOMOUNT;                    # restart on the restored spfile
```

#### Relocating a datafile during restore (new disk/path)
```rman
RUN {
  SET NEWNAME FOR DATAFILE <file#> TO '/new/path/file.dbf';   -- Windows: 'E:\oradata\file.dbf'
  RESTORE DATAFILE <file#>;
  SWITCH DATAFILE ALL;            -- make controlfile point at the new name
  RECOVER DATAFILE <file#>;
}
```
> 19c vs 23ai: RMAN restore/recover syntax is **identical**. Controlfile-autobackup
> and `RESTORE ... PREVIEW` behave the same. Capture any deltas in `version-notes.md`.

### Verification
```sql
SELECT open_mode FROM v$database;                    -- READ WRITE
SELECT file#, status FROM v$datafile;                -- all ONLINE/SYSTEM
SELECT * FROM v$recover_file;                         -- expect NO rows
-- run RMAN cross-check + a VALIDATE to confirm no new corruption:
```
```rman
rman target /
VALIDATE DATABASE;        # confirms physical integrity post-recovery
```
- [ ] App connectivity + data sanity confirmed.
- [ ] `log_event recovery media-recover T3 false ok ...`.

### Rollback / abort guidance
- Complete recovery is forward-only and **lossless**; there is normally nothing to
  "roll back" — but if you discover the wrong file was restored or a path is wrong,
  the DB is still MOUNT/datafile-OFFLINE, so re-run `RESTORE`/`RECOVER` with corrected
  inputs before `OPEN`.
- If recovery stalls on a **missing archived log**, restore that archivelog
  (`RESTORE ARCHIVELOG FROM SEQUENCE <n>;`) or, if irretrievable, you are forced into
  **incomplete** recovery (§1 PITR) — escalate, because that introduces data loss.
- Never `OPEN RESETLOGS` to "get past" an error in complete recovery unless you have
  consciously chosen incomplete recovery; doing so prematurely forfeits redo.

---

<a id="block-recover"></a>
## 4. Block media recovery (`RECOVER ... BLOCK`) — TIER 3

**Anchor:** `#block-recover` · **task-id:** `block-recover`

### When it applies
A small number of **individual corrupt blocks** are detected (ORA-01578, RMAN
`VALIDATE`, `DBVERIFY`, or `V$DATABASE_BLOCK_CORRUPTION`) while the rest of the
datafile/database is healthy. Block media recovery (BMR) repairs **only the corrupt
blocks**, online, leaving the rest of the database fully available — far cheaper than
restoring a whole datafile.

### Pre-flight checklist (plus universal list)
- [ ] Corruption is **localised to specific blocks** (not whole-file loss → that's §3).
- [ ] A **valid backup of the affected datafile** plus the redo since it exists, OR a
      synchronised **physical standby** is available (BMR can pull good blocks from a
      standby).
- [ ] Note the corrupt block list from `V$DATABASE_BLOCK_CORRUPTION` (RMAN populates
      it during `VALIDATE`/`BACKUP ... VALIDATE`).
- [ ] Approval token. Gate: `require_approval_token recovery block-recover ...#block-recover`.

### Identify corrupt blocks (read-only, safe)
```sql
-- dba_ai_conn read-only
SELECT file#, block#, blocks, corruption_type FROM v$database_block_corruption;  -- 19c & 23ai
```
```rman
rman target /
VALIDATE DATABASE;                 # or: VALIDATE DATAFILE <file#>;  -- refreshes the corruption list
```

### Execution (DESTRUCTIVE to the corrupt blocks only — token required)
> 19c and 23ai: **identical** syntax. Database can stay **OPEN**.
```rman
rman target /            # + catalog <wallet_catalog_alias> if cataloged

-- Repair every block RMAN currently knows to be corrupt (most common):
RECOVER CORRUPTION LIST;

-- Or repair a specific block / range explicitly:
-- RECOVER DATAFILE 7 BLOCK 1234;
-- RECOVER DATAFILE 7 BLOCK 1234 TO 1240;
-- Multiple: RECOVER DATAFILE 7 BLOCK 1234 DATAFILE 9 BLOCK 56;
```
> If a **physical standby** is in the Data Guard config, RMAN can source clean blocks
> from it automatically (no separate flag needed when the standby is reachable in the
> configuration). This is the fastest BMR path.

### Verification
```rman
rman target /
VALIDATE DATAFILE <file#>;          # confirm zero corrupt blocks remain
```
```sql
SELECT * FROM v$database_block_corruption;   -- expect NO rows after successful BMR
-- re-run the failing query / object scan that first reported ORA-01578.
```
- [ ] The object that reported corruption now scans cleanly.
- [ ] `log_event recovery block-recover T3 false ok ...`; emit_metric blocks_repaired.

### Rollback / abort guidance
- BMR only overwrites the named corrupt blocks with recovered copies; healthy data is
  untouched, so the blast radius is tiny. There is no "rollback" of a successful block
  repair (the block is simply now correct).
- If BMR **cannot find a clean source** (no good backup block, no standby, redo gap):
  stop. Escalate to datafile restore (§3) or, for an isolated unrecoverable segment,
  consider `DBMS_REPAIR` / segment rebuild under DBA + vendor guidance — but only if
  data loss for that segment is accepted under the change ticket.
- If corruption **keeps reappearing**, suspect the underlying storage/hardware — fix
  the media (cf. §3 pre-flight) before repeating BMR.

---

<a id="tspitr"></a>
## 5. Tablespace point-in-time recovery (TSPITR) — TIER 3

**Anchor:** `#tspitr` · **task-id:** `tspitr`

### When it applies
Recover **one or more tablespaces** to a past point while the rest of the database
stays at the present time — when a logical error is confined to a self-contained set
of tablespaces and you cannot afford whole-DB PITR. RMAN automates TSPITR via an
auxiliary instance (`RECOVER TABLESPACE ... UNTIL ... AUXILIARY DESTINATION`).
> Check the recovery set is **self-contained** (no relationships crossing out of the
> set) with `DBMS_TTS.TRANSPORT_SET_CHECK` first, or RMAN will refuse.

### Pre-flight checklist (plus universal list)
- [ ] The target tablespace set is **self-contained** (run the check below).
- [ ] Backups of those tablespaces **plus SYSTEM/SYSAUX/UNDO** for the target point
      exist and validate.
- [ ] **Auxiliary destination** path exists with free space for the auxiliary set.
- [ ] Accept that **objects in the recovered tablespaces lose changes after the
      target point**; the tablespaces are taken **offline** during TSPITR.
- [ ] Note: after TSPITR the recovered tablespaces' old backups are invalid — plan a
      **fresh backup** of them immediately after.
- [ ] Approval token. Gate: `require_approval_token recovery tspitr ...#tspitr`.

### Self-containment check (read-only, safe)
```sql
-- dba_ai_conn read-only
EXEC DBMS_TTS.TRANSPORT_SET_CHECK('USERS,APPDATA', incl_constraints=>TRUE, full_check=>TRUE);
SELECT * FROM transport_set_violations;     -- must be EMPTY to proceed
```

### Execution (DESTRUCTIVE to the tablespace set — token required)
> 19c and 23ai: same fully-automated TSPITR syntax.
```rman
rman target /            # + catalog <wallet_catalog_alias> if cataloged

RECOVER TABLESPACE users, appdata
  UNTIL TIME "TO_DATE('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')"
  AUXILIARY DESTINATION '/u01/app/oracle/aux_tspitr';   -- Windows: 'D:\oracle\aux_tspitr'
-- UNTIL SCN <scn>  or  UNTIL SEQUENCE <seq> THREAD 1  are also valid targets.
```
After RMAN completes, the tablespaces come back **OFFLINE**; bring them online and
**back them up immediately** (their pre-TSPITR backups are now unusable):
```sql
ALTER TABLESPACE users ONLINE;
ALTER TABLESPACE appdata ONLINE;
```
```rman
BACKUP TABLESPACE users, appdata;     -- mandatory: re-baseline backups post-TSPITR
```
> **23ai delta:** auxiliary-instance management for TSPITR is more automatic; command
> form unchanged. Record specifics in `version-notes.md`.

### Verification
```sql
SELECT tablespace_name, status FROM dba_tablespaces WHERE tablespace_name IN ('USERS','APPDATA');  -- ONLINE
-- application/data spot-check that the recovered tablespace content is at the target point.
```
- [ ] Data owner confirms the recovered content is correct.
- [ ] Fresh backup of the recovered tablespaces taken and verified.
- [ ] `log_event recovery tspitr T3 false ok ...`.

### Rollback / abort guidance
- If the self-containment check returns violations, **do not** proceed — TSPITR will
  fail or corrupt relationships. Either add the related tablespaces to the set or use
  whole-DB PITR (§1) / table recovery (§2) instead.
- The auxiliary instance work happens **outside** the live tablespaces until the final
  switch; if RMAN errors before that, the source tablespaces are unchanged — fix the
  input (space, target time) and re-run.
- If, after bringing online, the data is wrong, you can re-run TSPITR to a different
  target time (the tablespaces will be taken offline again) — provided you have **not**
  yet overwritten the only valid backups; this is why the immediate post-TSPITR backup
  is staged carefully and pre-flight OS snapshots matter.

---

<a id="dr-restore"></a>
## 6. Disaster recovery restore — alternate host / DR backups — TIER 3

**Anchor:** `#dr-restore` · **task-id:** `dr-restore`

### When it applies
The primary host/site is lost and you must **stand the database up on a different
host** from backups (and/or archive logs shipped offsite). Two distinct situations —
pick the right one:
- **6A. Data Guard exists** → the fast, lossless/low-loss path is a **failover** to the
  standby, *not* a backup restore. See "Data Guard failover" below; cross-reference the
  HA skill's switchover/failover runbook.
- **6B. No usable standby** → full **restore to an alternate host** from RMAN backups
  using `SET DBID`, restored controlfile/spfile, and `SET NEWNAME` for relocated files.

### Pre-flight checklist (plus universal list)
- [ ] Decide **failover vs restore** (6A vs 6B). If a standby is current, prefer failover.
- [ ] Target host has matching **Oracle version/patch level**, OS, and **same endianness**
      (different endianness → see §7 Cross-platform). Same `ORACLE_HOME` patch level.
- [ ] Backups (and archived redo) are **reachable from the target host** (NFS, object
      store, copied media). Note the **DBID** (record it now: `SELECT dbid FROM v$database`).
- [ ] Network/listener/`tnsnames` / wallet provisioned on the target host. Wallet copied
      securely (never plaintext creds on the command line).
- [ ] Capacity on target host for full datafile + redo footprint.
- [ ] Approval token. Gate: `require_approval_token recovery dr-restore ...#dr-restore`.

### 6A. Data Guard failover (preferred when a current standby exists)
> SYSDBA on the standby, supplied interactively. 19c & 23ai use the same DGMGRL flow.
```text
# Data Guard broker (recommended):
dgmgrl /                                  # OS/wallet auth; never pass plaintext creds
DGMGRL> SHOW CONFIGURATION;               # confirm standby is APPLY-ON and current
DGMGRL> VALIDATE DATABASE '<standby_db_unique_name>';   # pre-failover readiness check
DGMGRL> FAILOVER TO '<standby_db_unique_name>';         # promotes standby to primary
DGMGRL> SHOW CONFIGURATION;               # verify new primary
```
> Manual (no broker) failover and the reinstatement of the old primary as a new
> standby are covered in the HA/Data Guard skill's runbooks — **cross-reference that
> skill**; do not improvise the SQL `ALTER DATABASE ... FAILOVER` sequence here.
> **23ai delta:** broker `VALIDATE`/`FAILOVER` enhanced diagnostics; commands as above.

### 6B. Restore to an alternate host from backups (DESTRUCTIVE setup — token required)
```rman
# On the target host, with backups/archivelogs reachable and wallet in place:
rman target /
SET DBID <dbid>;                          # required: target host has no controlfile yet
STARTUP NOMOUNT;                          # uses a dummy init; restore real spfile next
RESTORE SPFILE FROM AUTOBACKUP;           # or FROM '<backup_piece_path>'
STARTUP FORCE NOMOUNT;
RESTORE CONTROLFILE FROM AUTOBACKUP;      # or FROM '<backup_piece_path>'
ALTER DATABASE MOUNT;

RUN {
  # Relocate every datafile to the target host's storage layout:
  SET NEWNAME FOR DATABASE TO '/u02/oradata/%U';     # Windows: 'F:\oradata\%U'
  RESTORE DATABASE;
  SWITCH DATABASE TO COPY;                # or SWITCH DATAFILE ALL after restore
  RECOVER DATABASE;                       # apply all available archived/online redo
}

# If all redo is present: complete recovery -> OPEN normally.
# If redo is missing (typical real DR): incomplete recovery -> RESETLOGS.
ALTER DATABASE OPEN RESETLOGS;            # use OPEN; (no resetlogs) only if recovery was complete
```
Also recreate **redo log file paths** and **temp files** for the new host layout:
```sql
-- AS SYSDBA, after MOUNT/OPEN as appropriate:
ALTER DATABASE RENAME FILE '<old_redo_path>' TO '<new_redo_path>';   -- if needed pre-open
-- recreate tempfiles if they did not come across:
ALTER TABLESPACE temp ADD TEMPFILE '/u02/oradata/temp01.dbf' SIZE 1G;
```
> 19c vs 23ai: alternate-host restore syntax is **identical**. `SET DBID` +
> autobackup-based controlfile/spfile restore behaves the same on both.

### Verification
```sql
SELECT name, dbid, open_mode, database_role FROM v$database;   -- correct DB, READ WRITE
SELECT file#, status FROM v$datafile;                           -- all online
SELECT member, status FROM v$logfile;                           -- redo present
SELECT * FROM v$recover_file;                                   -- no rows
```
- [ ] Listener registration + app connectivity from the DR network confirmed.
- [ ] If failover (6A): old primary reinstated as standby (per HA skill) or flagged
      for rebuild.
- [ ] `log_event recovery dr-restore T3 false ok role=<primary|standby> ...`.

### Rollback / abort guidance
- DR restore on an alternate host **does not touch the original primary** (which is
  presumed lost) — so "rollback" means simply discarding the half-built DR instance
  (`SHUTDOWN ABORT`, remove restored files) and restarting the restore cleanly.
- **Failover is not trivially reversible**: once you `FAILOVER`, the old primary must
  be **reinstated/rebuilt** as a standby; do not also open the old primary read-write
  (split-brain). Coordinate with the HA/Data Guard runbook before and after.
- Mismatched patch level/endianness on the target host will fail or silently misbehave
  — abort and fix the environment rather than forcing it.

---

<a id="xplatform"></a>
## 7. Cross-platform backup / restore (`CONVERT`, endianness) — TIER 3

**Anchor:** `#xplatform` · **task-id:** `xplatform`

### When it applies
Move/restore a database or tablespace **between platforms of different endianness**
(e.g. AIX/SPARC big-endian → Linux x86-64 little-endian), or migrate cross-platform
during a recovery/relocation. RMAN `CONVERT` translates datafile byte order; same-endian
moves usually need **no** conversion (a plain restore/transport works).

### Pre-flight checklist (plus universal list)
- [ ] Determine **source and target endianness** (query below). If they **match**, you
      likely do **not** need `CONVERT` — use a normal restore/transport (§3/§6) and skip
      conversion.
- [ ] Tablespaces to move are **self-contained & READ ONLY** during transport
      (`DBMS_TTS.TRANSPORT_SET_CHECK`). Full-DB cross-platform uses the cross-platform
      backup/transport workflow.
- [ ] Compatible Oracle versions on both ends; target `COMPATIBLE` >= source where required.
- [ ] Free space for **both** the source copy and the converted output.
- [ ] Approval token. Gate: `require_approval_token recovery xplatform ...#xplatform`.

### Determine endianness (read-only, safe)
```sql
-- dba_ai_conn read-only, on BOTH source and target
SELECT d.platform_name, d.platform_id, tp.endian_format
  FROM v$database d
  JOIN v$transportable_platform tp ON tp.platform_name = d.platform_name;   -- 19c & 23ai
SELECT platform_name, endian_format FROM v$transportable_platform ORDER BY platform_name;
```

### Execution (token required)

**A) Cross-platform transportable tablespace (different endianness):**
```sql
-- SOURCE: make the set read only first
ALTER TABLESPACE appdata READ ONLY;
```
```rman
# SOURCE host: convert datafiles to the TARGET platform's endianness
rman target /
CONVERT TABLESPACE appdata
  TO PLATFORM 'Linux x86 64-bit'
  FORMAT '/u01/stage/xplat/%U';        -- Windows source: 'D:\stage\xplat\%U'
```
Move the converted datafiles + the exported metadata (Data Pump `TRANSPORT_TABLESPACES`)
to the target, then plug in:
```sql
-- TARGET: import the transportable set metadata, then make writable
-- (expdp/impdp TRANSPORT_TABLESPACES on metadata; datafiles already converted)
ALTER TABLESPACE appdata READ WRITE;
```
Alternatively convert **on the target** with `CONVERT DATAFILE ... FROM PLATFORM`:
```rman
# TARGET host variant:
CONVERT DATAFILE '/u02/stage/appdata01.dbf'
  FROM PLATFORM 'AIX-Based Systems (64-bit)'
  FORMAT '/u02/oradata/appdata01.dbf';
```

**B) Full cross-platform database (cross-platform backup):**
```rman
# SOURCE (place DB read only / mount for consistency as the procedure requires):
BACKUP TO PLATFORM 'Linux x86 64-bit'
  FORMAT '/u01/stage/xplat/full_%U'
  DATABASE;
# TARGET: RESTORE ... then RECOVER using the cross-platform backup + incremental rolls.
```
> **23ai delta:** broader cross-platform support and improved `BACKUP/RESTORE ... TO
> PLATFORM` with reduced read-only downtime; the `CONVERT TABLESPACE/DATAFILE` forms
> above remain valid. Confirm exact platform names via `V$TRANSPORTABLE_PLATFORM` on
> your release and record in `version-notes.md`.

### Verification
```sql
-- TARGET, dba_ai_conn read-only
SELECT tablespace_name, status, plugged_in FROM dba_tablespaces;   -- expected tablespaces present
SELECT tablespace_name, status FROM dba_tablespaces WHERE tablespace_name='APPDATA';  -- READ WRITE
SELECT COUNT(*) FROM <OWNER>.<SAMPLE_TABLE>;                        -- row-count sanity
```
```rman
rman target /
VALIDATE TABLESPACE appdata;    # confirm no corruption introduced by the move
```
- [ ] Block-integrity check on converted files passes; app/data sanity confirmed.
- [ ] Source tablespace returned to READ WRITE only after a successful target import.
- [ ] `log_event recovery xplatform T3 false ok ...`.

### Rollback / abort guidance
- `CONVERT` writes **new** files; the **source datafiles are not modified**, so aborting
  is safe — discard the converted output and the staged copies.
- Source tablespaces were set **READ ONLY**, not dropped: if the migration is abandoned,
  set them `READ WRITE` again on the source to resume normal operation.
- If endianness was misidentified and you converted unnecessarily (or the wrong way),
  the converted files are simply unusable — re-run with the correct `TO/FROM PLATFORM`
  values; nothing in the live source is lost.

---

<a id="dr-drill"></a>
## 8. Recovery testing / DR drill (`RESTORE ... VALIDATE` / `PREVIEW`) — TIER 3

**Anchor:** `#dr-drill` · **task-id:** `dr-drill`

### When it applies
**Prove that recovery works** before you ever need it: validate backups are restorable,
rehearse the full restore on a **scratch / isolated host**, and measure RTO. This is the
one section that is mostly **non-destructive on the production DB** (the `VALIDATE`/
`PREVIEW` steps change nothing), **but** it is classified **TIER 3** because the
*scratch-host full-restore rehearsal* spins up a live copy and **must never touch
production** — same DBID, wrong listener, or wrong host can clobber the real database.
Treat the whole drill as T3, gate it, and run the restore-on-scratch on an **isolated**
host/network.

### Pre-flight checklist (plus universal list)
- [ ] Scratch host is **isolated** from production (separate listener, no `tnsnames`
      entry that points clients at it, distinct storage). It must **not** be able to
      register as the production service.
- [ ] You are explicitly testing — confirm with the team this is a **drill**, with a
      drill change ticket. Record target RTO/RPO to measure against.
- [ ] Backups + archivelogs reachable from the scratch host; DBID noted.
- [ ] Approval token (drill ticket). Gate: `require_approval_token recovery dr-drill ...#dr-drill`.

### Non-destructive validation (safe to run against production backups)
> These **read** backups and verify restorability without restoring anything. Safe,
> but still run under the drill ticket for auditability. 19c & 23ai identical.
```rman
rman target /            # + catalog <wallet_catalog_alias> if cataloged

# Will the backups + archivelogs actually satisfy a full restore? (no files written)
RESTORE DATABASE PREVIEW SUMMARY;
RESTORE ARCHIVELOG ALL PREVIEW SUMMARY;

# Read every required backup piece and check it is intact/restorable (no files written):
RESTORE DATABASE VALIDATE;
RESTORE CONTROLFILE VALIDATE;
RESTORE ARCHIVELOG ALL VALIDATE;

# Physical/logical block integrity of the backups & DB:
VALIDATE DATABASE;                 # add CHECK LOGICAL for logical corruption scan:
VALIDATE CHECK LOGICAL DATABASE;
```
```sql
-- After VALIDATE, confirm nothing flagged corrupt (dba_ai_conn read-only):
SELECT * FROM v$database_block_corruption;     -- expect NO rows
SELECT status, COUNT(*) FROM v$backup_set GROUP BY status;
```

### Full rehearsal on the scratch host (live restore — isolated; token required)
> This is the destructive-capable part: it creates a real instance from the backups.
> Run it **only on the isolated scratch host**. It is the §6B procedure performed as a
> rehearsal:
```rman
# ON SCRATCH HOST ONLY (isolated). Confirm $ORACLE_SID / host are the SCRATCH ones!
rman target /
SET DBID <dbid>;
STARTUP NOMOUNT;
RESTORE CONTROLFILE FROM AUTOBACKUP;
ALTER DATABASE MOUNT;
RUN {
  SET NEWNAME FOR DATABASE TO '/scratch/oradata/%U';   -- scratch storage only
  RESTORE DATABASE;
  SWITCH DATABASE TO COPY;
  RECOVER DATABASE;
}
ALTER DATABASE OPEN RESETLOGS;     # opens the rehearsed copy; new incarnation, isolated
```
Measure: time each phase, confirm RTO/RPO, then **tear the scratch copy down**.

### Verification
```sql
-- On scratch host: prove the rehearsed DB opened and is consistent.
SELECT name, dbid, open_mode FROM v$database;        -- scratch DB, READ WRITE
SELECT COUNT(*) FROM <OWNER>.<SAMPLE_TABLE>;          -- data present at expected point
SELECT * FROM v$recover_file;                         -- no rows
```
- [ ] `RESTORE ... PREVIEW/VALIDATE` reported all required pieces present and intact.
- [ ] Scratch rehearsal opened cleanly; **measured RTO recorded** vs target.
- [ ] Drill outcome + timings logged: `log_event recovery dr-drill T3 false ok rto_minutes=<n> ...`;
      `emit_metric recovery dr-drill T3 false rto_minutes <n>`.

### Rollback / abort guidance
- The `VALIDATE`/`PREVIEW` steps write nothing — there is nothing to undo; abort any
  time.
- The scratch rehearsal must be **destroyed** afterwards: `SHUTDOWN ABORT` and delete
  the scratch datafiles/controlfiles, or remove the scratch VM. **Never** let the
  rehearsed copy register with production clients (DBID/service collision = data risk).
- If the drill reveals a gap (missing archivelog, corrupt backup, blown RTO), that is a
  **finding to remediate**, not a failure to force past — fix the backup strategy and
  re-drill. The whole point of the drill is to find these before a real disaster.

---

## Cross-references & escalation

- **Backup-side tasks (T1/T2)** — backup status, scheduled L0/L1 backups, `CONFIGURE`,
  crosscheck+delete within retention, Data Pump export, restore-point creation — live in
  this skill's `scripts/` and `sql/` (auto-executable at T2 with `--dry-run` default).
  Those are the *inputs* these recoveries depend on; keep them green.
- **Data Guard switchover/failover & standby reinstatement** beyond the failover step in
  §6 belong to the **HA / Data Guard skill** — cross-reference its runbooks; do not
  improvise role transitions here.
- **Version deltas (19c vs 23ai)** noted inline are consolidated in
  `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is ever asked to "just run the recovery," the correct response is to print
  the relevant section, log `outcome=blocked code=6`, and wait for a human with a token.

---

# Appendix: Verification & catalog-maintenance escape hatches (TIER 3)

> Added by the **backup verification, validation & catalog maintenance** task family.
> The day-to-day verification/validation/crosscheck/catalog work is T1/T2 and lives in
> `scripts/` (auto-executable at T2 with `--dry-run` default). The sections below are the
> **T3 escape hatches** that those T2 scripts deliberately REFUSE to perform automatically
> (they print this runbook and exit `EX_APPROVAL`=6 instead). Same rules as above: human
> operator, approval token, wallet-only secrets, never `user/pass@db`.

<a id="delete-force"></a>
## A1. DELETE FORCE / force-purge backups — TIER 3 (DESTRUCTIVE)

**Anchor:** `#delete-force` · **task-id:** `crosscheck-prune-l2` (force escalation)

**When:** `crosscheck_delete.sh --force` / `crosscheck_delete.ps1 -Force` was requested.
The normal T2 path (`DELETE NOPROMPT OBSOLETE/EXPIRED` within retention) could not remove
a piece (tape gone, permission, record/file mismatch) and someone wants to force
repository removal regardless of physical state.

**Why NOT automated:** `DELETE FORCE` removes catalog/controlfile records even when RMAN
cannot confirm the physical object, so a still-needed backup can be lost from the
repository. The T2 script refuses `--force`, prints this section, and exits 6.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand (`--token <CHG...>`).
- [ ] Confirmed the piece is genuinely gone or genuinely unwanted (checked media/tape).
- [ ] A current, **validated** backup exists that does NOT depend on what you are forcing
      (run `scripts/validate_backup.sh --execute` and `scripts/checks/check_backup_status.sh`).
- [ ] Recovery window still satisfied **after** the force-delete.

### Commands (copy-paste, run by a human)
```rman
rman target / catalog <wallet_catalog_alias>      # wallet/OS auth; NEVER user/pass

# 1) See exactly what is at issue first (read-only):
RMAN> CROSSCHECK BACKUP;
RMAN> LIST EXPIRED BACKUP;
RMAN> REPORT OBSOLETE;

# 2) Force-delete ONLY the specific, confirmed-unwanted objects (narrowest scope):
RMAN> DELETE FORCE NOPROMPT EXPIRED BACKUP;
# or narrowest:
RMAN> DELETE FORCE NOPROMPT BACKUPPIECE '<piece_handle>';

# 3) Reconcile + verify:
RMAN> CROSSCHECK BACKUP;
RMAN> REPORT OBSOLETE;
```
> 19c & 23ai: `DELETE FORCE` syntax identical.

### Rollback / abort
There is **no undo** for a forced record delete. If you forced a still-needed backup, take
a fresh backup IMMEDIATELY and re-`CATALOG` any pieces that still exist on disk. Then re-run
`scripts/validate_backup.sh` and `scripts/checks/check_backup_status.sh`.

---

<a id="drop-catalog"></a>
## A2. UNREGISTER DATABASE / DROP CATALOG — TIER 3 (STRUCTURAL/DESTRUCTIVE)

**Anchor:** `#drop-catalog` · **task-id:** `catalog-maint-l2` (structural escalation)

**When:** decommissioning a database from the recovery catalog, or tearing down a
recovery-catalog schema. `catalog_maintenance.sh/.ps1` deliberately does NOT do this
(it only does resync/register/purge-reconcile at T2).

**Why NOT automated:** `UNREGISTER DATABASE` erases all of that DB's backup metadata from
the catalog; `DROP CATALOG` removes the entire catalog schema. Both are irreversible
structural changes affecting recoverability.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand.
- [ ] DB is truly being decommissioned (or you have an exported catalog / controlfile-based
      repository fallback).
- [ ] No other DB shares the catalog schema you are about to drop.
- [ ] DBID noted (`SELECT dbid FROM v$database;` via `dba_ai_conn`).

### Commands (copy-paste, run by a human)
```rman
rman target / catalog <wallet_catalog_alias>

# Unregister a single database (within an existing catalog):
RMAN> UNREGISTER DATABASE;                 # prompts to confirm; answer YES knowingly
# or by name when connected only to the catalog:
RMAN> UNREGISTER DATABASE <db_name>;

# Drop the entire catalog schema (run as the catalog OWNER connection):
rman catalog <wallet_catalog_owner_alias>
RMAN> DROP CATALOG;                         # type DROP CATALOG; again to confirm
```
> 19c & 23ai: identical. (23ai may additionally use a guaranteed-restore/retention model
> — confirm per release in `version-notes.md`.)

### Rollback / abort
None for `DROP CATALOG`. Recreate via `#create-catalog`, then `REGISTER DATABASE` +
`RESYNC CATALOG` from each target controlfile to repopulate what the controlfile window
still covers (older records beyond that window are lost).

---

<a id="create-catalog"></a>
## A3. CREATE CATALOG bootstrap — TIER 3 (STRUCTURAL DDL, one-time)

**Anchor:** `#create-catalog` · **task-id:** `catalog-maint-l2` (bootstrap)

**When:** first-time recovery-catalog setup — a one-time privileged DDL bootstrap.
`catalog_maintenance` assumes the catalog already exists; if `--action register/resync`
reports the catalog/schema is missing, use this.

**Why NOT automated:** one-time privileged DDL (schema + `RECOVERY_CATALOG_OWNER` grant)
that must be done deliberately, not by a scheduler.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand.
- [ ] Catalog database + tablespace provisioned for the catalog owner.
- [ ] Catalog-owner account exists with `RECOVERY_CATALOG_OWNER`, created via a
      privileged connection per your standards (wallet-backed, never plaintext).

### Commands (copy-paste, run by a human)
```sql
-- On the CATALOG database, via a privileged connection (resolve password from the
-- wallet; never type it):
-- CREATE USER rcat_owner ... DEFAULT TABLESPACE rcat_ts QUOTA UNLIMITED ON rcat_ts;
-- GRANT RECOVERY_CATALOG_OWNER TO rcat_owner;
```
```rman
# As the catalog owner (wallet alias), create + register:
rman catalog <wallet_catalog_owner_alias>
RMAN> CREATE CATALOG;

rman target / catalog <wallet_catalog_owner_alias>
RMAN> REGISTER DATABASE;
RMAN> RESYNC CATALOG;
```
> 19c & 23ai: `CREATE CATALOG` identical.

### Post-checks
- `scripts/catalog_maintenance.sh --action resync` (T2) should now run clean.
- `scripts/checks/check_backup_status.sh` and a `scripts/validate_backup.sh --execute`
  pass confirm catalog visibility and backup integrity.
