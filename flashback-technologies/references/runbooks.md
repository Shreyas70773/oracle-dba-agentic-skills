# Oracle DBA - Flashback Technologies: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **Every procedure in this file is TIER 3 (DESTRUCTIVE / RECOVERY / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs `FLASHBACK DATABASE`, enables/disables
>   flashback DB, or alters DB-wide supplemental logging. By design.
> - Each requires a **human-supplied approval token / change ticket** at runtime, enforced by
>   `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell) from
>   `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow: **a human operator reads the runbook, completes the pre-flight
>   checklist, obtains an approval token, then runs the exact commands below by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the relevant
> runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a human supplies a
> valid token. Do not connect, do not flash back, do not toggle DB-wide settings.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named connection
  **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step explicitly says
  `AS SYSDBA`** — `FLASHBACK DATABASE` genuinely needs SYSDBA for `STARTUP MOUNT` /
  `ALTER DATABASE ... OPEN RESETLOGS`. When SYSDBA is required, the operator supplies that
  privileged connection **interactively**; it is never the default and never auto-executed.
- **RMAN** (only used in the abort/recover-forward branch) connects with **OS / wallet
  authentication only** (`rman target /`). **NEVER** put `sys/password@db` on any command line.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv, env, files,
  or these runbooks. Placeholders like `<RP_NAME>`, `<SCN>` are values you substitute.
- **Logging**: when an operator drives a procedure from a wrapper, log each significant event
  with `log_event flashback <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/flashback/flashback.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/flashback/flashback.log`
- **Approval gate (every section).** Before any destructive step, the operator must pass a real
  change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token flashback <task-id> \
    ".claude/skills/oracle-dba/flashback-technologies/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill flashback -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/flashback-technologies/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is rejected
  with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, EE, single-instance
  **and** Data Guard, on-prem. Per-version deltas are called out inline and summarised in
  `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with stakeholders.
2. [ ] **Incident understood**: you know *what* is wrong and *to what point* you must rewind.
       For FLASHBACK DATABASE you are rewinding the **entire database** — confirm a smaller
       remedy (Flashback Table/Drop/Transaction, TSPITR, RECOVER TABLE) cannot do the job.
3. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB` / host. The
       classic catastrophe is flashing back the wrong database.
4. [ ] **Current state captured for rollback/forward**: note `CURRENT_SCN`, `SYSTIMESTAMP`,
       current incarnation, and (strongly) create a **GUARANTEED restore point NOW** so you can
       flash *forward* to "right before the flashback" if the chosen target was wrong, and/or
       take a fresh controlfile autobackup + spfile snapshot.
5. [ ] **Capacity**: enough flashback-log / FRA space to rewind to the target (check the
       flashback window below) and enough archive space for the subsequent operations.
6. [ ] **Data Guard awareness**: FLASHBACK DATABASE on the primary will diverge any standby
       unless the standby is also flashed back / re-synced. Decide and coordinate FIRST
       (see the DG branch in §1). Downstream GoldenGate / logical replicas must be reconciled.
7. [ ] **Multitenant scope**: 19c+ is CDB-by-default; 23ai is CDB-only (non-CDB desupported).
       Decide whether you are flashing the **whole CDB** or a **single PDB**
       (`FLASHBACK PLUGGABLE DATABASE`). Pick the correct scope.
8. [ ] **Communication**: declare the maintenance start; keep the rollback/abort plan from the
       relevant section open in front of you.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Flashback Database (whole-DB / PDB rewind) | [`#flashback-database`](#flashback-database) | `FLASHBACK DATABASE TO {RESTORE POINT\|SCN\|TIMESTAMP}` + `OPEN RESETLOGS` |
| 2 | Enable / disable FLASHBACK DATABASE & size flashback logs | [`#enable-flashback`](#enable-flashback) | `ALTER DATABASE FLASHBACK ON/OFF`, `db_flashback_retention_target` |
| 3 | Enable supplemental logging (Transaction Backout prereq) | [`#supplemental-logging`](#supplemental-logging) | `ALTER DATABASE ADD SUPPLEMENTAL LOG DATA ...` |

---

<a id="flashback-database"></a>
## 1. Flashback Database — whole-DB / PDB rewind — TIER 3

**Anchor:** `#flashback-database` · **task-id:** `flashback-database`

### When it applies
Rewind the **entire database** (or a single PDB) to a past point — a **guaranteed restore
point**, an **SCN**, or a **timestamp** — typically after a wide logical error (bad release,
mass DML/DDL, erroneous truncate across many objects) when per-object flashback is not enough.
`FLASHBACK DATABASE` uses **flashback logs** (and archived redo) and **discards all changes
after the target point**; you then `OPEN RESETLOGS`, creating a **new incarnation**.

> **Prefer a smaller tool if it fits.** Flashback Table/Drop/Transaction (this skill, T2) and
> `RECOVER TABLE`/TSPITR (backup-and-recovery skill, T3) are far less disruptive. Use
> FLASHBACK DATABASE only when the blast radius truly is the whole DB and you have either
> FLASHBACK DATABASE ON or a guaranteed restore point pinned at/before the target. It is the
> fast alternative to whole-DB **PITR** (`references/.../backup-and-recovery/runbooks.md#pitr`)
> — same end state (rewound + RESETLOGS), but seconds-to-minutes instead of a full restore,
> *if* the flashback window covers the target.

### Pre-flight checklist (in addition to the universal list)
- [ ] **Exact target** chosen: a guaranteed restore point name, an SCN, or a timestamp
      confirmed against `V$LOG_HISTORY` / app evidence. Prefer a **restore point** — it is the
      most precise, operator-intended anchor.
- [ ] **Flashback capability confirmed**: either `FLASHBACK_ON = YES` (or `RESTORE POINT ONLY`)
      **or** a guaranteed restore point exists at/before the target (queries below).
- [ ] **Flashback window covers the target**: `OLDEST_FLASHBACK_TIME` / `OLDEST_FLASHBACK_SCN`
      from `V$FLASHBACK_DATABASE_LOG` is **older than** your target. If not, you CANNOT flash
      back that far — escalate to PITR/restore.
- [ ] **A fresh guaranteed restore point taken NOW** (`CREATE RESTORE POINT pre_flashback
      GUARANTEE FLASHBACK DATABASE`) so you can flash *forward* if the target was wrong.
- [ ] **Data Guard plan** decided (see DG branch). Everyone understands post-target data is
      **lost** and the DB gets a **new incarnation** (replicas must be reconciled).
- [ ] Approval token in hand. Gate: `require_approval_token flashback flashback-database ...#flashback-database`.

### Determine / verify capability and target (read-only, safe — via `dba_ai_conn`)
```sql
ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';
-- Is flashback usable, and how far back can we go?
SELECT log_mode, flashback_on FROM v$database;                 -- ARCHIVELOG + (YES|RESTORE POINT ONLY)
SELECT oldest_flashback_scn,
       TO_CHAR(oldest_flashback_time,'YYYY-MM-DD HH24:MI:SS') AS oldest_flashback_time,
       retention_target, ROUND(flashback_size/1024/1024) AS flashback_mb
  FROM v$flashback_database_log;                               -- target must be NEWER than oldest_*
-- Candidate anchors:
SELECT name, scn, guarantee_flashback_database, time FROM v$restore_point ORDER BY scn;  -- 19c & 23ai
SELECT CURRENT_SCN FROM v$database;
-- Map a wall-clock time to an SCN if flashing back by time:
SELECT TIMESTAMP_TO_SCN(TO_TIMESTAMP('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS')) AS scn FROM dual;
-- FRA / flashback space headroom:
SELECT * FROM v$recovery_area_usage;                           -- watch FLASHBACK LOG percent_space_used
```

### Capture a forward anchor BEFORE rewinding (safe; strongly recommended)
```sql
-- AS SYSDBA or via dba_ai_conn with the privilege: lets you flash FORWARD if the target is wrong.
CREATE RESTORE POINT pre_flashback GUARANTEE FLASHBACK DATABASE;
SELECT name, scn FROM v$restore_point WHERE name='PRE_FLASHBACK';
```

### Execution (DESTRUCTIVE — only after token accepted; SYSDBA interactive)
> 19c and 23ai: **identical** `FLASHBACK DATABASE` syntax. The DB must be **MOUNTed**
> (not open) for a whole-CDB flashback. A single PDB is flashed while the CDB is open but the
> PDB is closed (`ALTER PLUGGABLE DATABASE <pdb> CLOSE`).

**A) Whole database (whole CDB):**
```sql
-- AS SYSDBA, interactive:
SHUTDOWN IMMEDIATE;
STARTUP MOUNT;

-- Choose EXACTLY ONE target form:
FLASHBACK DATABASE TO RESTORE POINT before_release;            -- (a) by restore point (preferred)
-- FLASHBACK DATABASE TO SCN 12345678;                         -- (b) by SCN
-- FLASHBACK DATABASE TO TIMESTAMP TO_TIMESTAMP('2026-06-03 13:45:00','YYYY-MM-DD HH24:MI:SS');  -- (c) by time

-- REVIEW before committing to the new incarnation:
ALTER DATABASE OPEN READ ONLY;        -- inspect data at the target point (does NOT resetlogs)
-- ...verify the bad change is gone and good data present...
SHUTDOWN IMMEDIATE; STARTUP MOUNT;    -- if you need to flash to a DIFFERENT target, repeat FLASHBACK now

-- Commit to it (point of no return for the discarded changes):
ALTER DATABASE OPEN RESETLOGS;        -- new incarnation; mandatory after flashback
```
> If you opened READ ONLY and the target is **wrong**, you can `FLASHBACK DATABASE TO <other>`
> again (still mounted) or recover **forward** (see abort guidance) — *as long as you have not
> yet `OPEN RESETLOGS`*.

**B) Single PDB (19c multitenant & 23ai):**
```sql
-- AS SYSDBA, CDB open:
ALTER PLUGGABLE DATABASE <PDB_NAME> CLOSE;
FLASHBACK PLUGGABLE DATABASE <PDB_NAME> TO RESTORE POINT before_release;   -- or TO SCN / TO TIMESTAMP
ALTER PLUGGABLE DATABASE <PDB_NAME> OPEN RESETLOGS;
```
> A **PDB-local** restore point must have been created inside the PDB beforehand
> (`CREATE RESTORE POINT ... ` while connected to the PDB). PDB flashback needs the CDB in
> ARCHIVELOG and local undo for the PDB.
> **23ai delta:** PDB-level flashback is more self-contained (per-PDB flashback logs); the
> command form above is unchanged. Record exact observed behaviour in `version-notes.md`.

### Data Guard branch (coordinate FIRST)
Flashing back a **primary** diverges any physical standby unless you also rewind it:
```text
# Typical sequence with a physical standby (broker or manual):
1. Stop redo apply / defer transport to the standby.
2. Flash back the PRIMARY to the restore point/SCN (steps above).
3. Flash back the STANDBY to the SAME (or slightly earlier) restore point/SCN, OR re-create it.
   Standby flashback (AS SYSDBA on the standby):
     ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;
     FLASHBACK DATABASE TO SCN <same_or_earlier_scn>;
     ALTER DATABASE RECOVER MANAGED STANDBY DATABASE DISCONNECT FROM SESSION;
4. After primary OPEN RESETLOGS, the standby (flashed to <= primary's resetlogs SCN) follows the
   new incarnation automatically; verify with DGMGRL SHOW CONFIGURATION.
```
> A guaranteed restore point on the standby (or a snapshot standby converted back) is the
> clean way to keep both sides aligned. Defer detailed role-transition steps to the
> **HA / Data Guard skill**; do not improvise `FAILOVER`/`SWITCHOVER` here.
> **23ai delta:** broker assistance for coordinated flashback is richer; flow above is valid
> on both releases.

### Verification
```sql
-- AS SYSDBA / dba_ai_conn read-only
SELECT open_mode, database_role FROM v$database;                       -- READ WRITE
SELECT incarnation#, status, resetlogs_time
  FROM v$database_incarnation ORDER BY incarnation#;                   -- a NEW CURRENT incarnation
SELECT name, open_mode FROM v$pdbs;                                    -- PDBs OPEN where expected
```
- [ ] Application/data spot-check confirms the bad change is gone and good data is present.
- [ ] Standby (if any) is reconciled and applying on the new incarnation.
- [ ] Drop the temporary forward anchor once satisfied (frees flashback space):
      `DROP RESTORE POINT pre_flashback;` (via `scripts/restore_point.sh drop --name pre_flashback --confirm-drop --execute`).
- [ ] `log_event flashback flashback-database T3 false ok ...`; emit a downtime metric.

### Rollback / abort guidance
- **Before `OPEN RESETLOGS`** you are fully recoverable: the DB is MOUNTed at the flashed point.
  - To pick a **different (earlier/later within window)** target: just re-run `FLASHBACK
    DATABASE TO <other>` while mounted.
  - To **undo the flashback entirely** (go back to "now"): recover **forward** with RMAN —
    `RECOVER DATABASE;` rolls forward applying redo past the flashback point — *only* if no
    `OPEN RESETLOGS` has happened. The `pre_flashback` guaranteed restore point you took in
    pre-flight is the explicit forward anchor (`FLASHBACK DATABASE TO RESTORE POINT pre_flashback`).
- **After `OPEN RESETLOGS`** the discarded changes are gone for this incarnation. To get them
  back you must navigate incarnations and restore/recover from a backup that covers the later
  point (`RMAN> RESET DATABASE TO INCARNATION <n>; RESTORE/RECOVER ...`) — this is why the
  pre-flight forward anchor and current-state capture are mandatory.
- **Flashback fails (ORA-38754 "FLASHBACK DATABASE not started; required redo log not available",
  ORA-38729 "Not enough flashback database log data", ORA-38757 "Database must be mounted and
  not open")**: you are asking to go **further back than the flashback window** or the DB is in
  the wrong state. Do **not** force it. Fix the state (MOUNT) or escalate to **PITR / restore**
  (backup-and-recovery `#pitr` / `#media-recover`) which can use archived redo beyond the
  flashback window.
- If a standby cannot be reconciled, plan to **rebuild** it rather than leaving a split
  incarnation (coordinate with the HA/Data Guard skill).

---

<a id="enable-flashback"></a>
## 2. Enable / disable FLASHBACK DATABASE & size flashback logs — TIER 3 (STRUCTURAL)

**Anchor:** `#enable-flashback` · **task-id:** `enable-flashback`

### When it applies
Turn the database's **FLASHBACK DATABASE** capability ON (so future whole-DB rewinds are
possible without a pre-existing guaranteed restore point) or OFF, and size the flashback-log
retention. This is a **DB-wide structural setting** that consumes FRA space continuously, so it
is T3 and human-driven — the T2 restore-point script never toggles it.

> You do **not** need FLASHBACK DATABASE ON to use a **guaranteed restore point** for a single
> future rewind (a guaranteed RP pins flashback logs on its own). Turn flashback fully ON when
> you want a rolling rewind window for the whole DB (e.g. standby reinstate-after-failover,
> frequent test rewinds).

### Pre-flight checklist (plus universal list)
- [ ] ARCHIVELOG mode and a configured FRA (`db_recovery_file_dest` + `..._size`) with **room
      to grow** — flashback logs are written continuously.
- [ ] Retention target decided (`db_flashback_retention_target`, minutes; default 1440 = 1 day).
- [ ] In **19c**, enabling flashback DB requires the database **MOUNTed** (not open). In **23ai**
      `ALTER DATABASE FLASHBACK ON` can be issued while the database is **OPEN** (online enable).
      Confirm against your patch level and plan the window accordingly.
- [ ] Approval token. Gate: `require_approval_token flashback enable-flashback ...#enable-flashback`.

### Inspect (read-only, safe — via `dba_ai_conn`)
```sql
SELECT log_mode, flashback_on FROM v$database;
SELECT name, value FROM v$parameter
 WHERE name IN ('db_recovery_file_dest','db_recovery_file_dest_size','db_flashback_retention_target');
SELECT * FROM v$recovery_area_usage;        -- ensure FRA headroom before enabling
```

### Execution (STRUCTURAL — token required; SYSDBA interactive)
```sql
-- AS SYSDBA. Set retention first (minutes); 4320 = 3 days, for example:
ALTER SYSTEM SET db_flashback_retention_target=4320 SCOPE=BOTH;

-- 19c (MOUNT required):
SHUTDOWN IMMEDIATE;
STARTUP MOUNT;
ALTER DATABASE FLASHBACK ON;
ALTER DATABASE OPEN;

-- 23ai (online enable supported):
ALTER DATABASE FLASHBACK ON;           -- DB may stay OPEN; verify on your release

-- To turn it OFF (frees all flashback logs immediately and irreversibly):
ALTER DATABASE FLASHBACK OFF;          -- 19c: MOUNT; 23ai: may be online
```
> Per-PDB flashback (where supported) is set with
> `ALTER PLUGGABLE DATABASE <pdb> FLASHBACK ON;` against the connected PDB. Confirm support on
> your release. **23ai delta:** online enable + per-PDB flashback handling are improved; record
> specifics in `version-notes.md`.

### Verification
```sql
SELECT flashback_on FROM v$database;                                   -- YES (or RESTORE POINT ONLY)
SELECT retention_target, ROUND(flashback_size/1024/1024) AS flashback_mb
  FROM v$flashback_database_log;
```
- [ ] FRA usage trending as expected (re-check `v$recovery_area_usage` after a load cycle).
- [ ] `log_event flashback enable-flashback T3 false ok flashback_on=YES ...`.

### Rollback / abort guidance
- Re-issue `ALTER DATABASE FLASHBACK OFF` to disable (immediately frees flashback logs — you
  lose the rolling rewind window). Re-enabling later starts a fresh window from that moment.
- If enabling **fails for FRA space**, do not force it — grow `db_recovery_file_dest_size` or
  reclaim FRA (archivelog/backup cleanup via the backup-and-recovery skill) first.
- Guaranteed restore points pin flashback logs **even when flashback is OFF**; if FRA fills
  because of a forgotten guaranteed RP, drop it via `scripts/restore_point.sh drop`.

---

<a id="supplemental-logging"></a>
## 3. Enable supplemental logging — TIER 3 (STRUCTURAL prerequisite for Transaction Backout)

**Anchor:** `#supplemental-logging` · **task-id:** `supplemental-logging`

### When it applies
`DBMS_FLASHBACK.TRANSACTION_BACKOUT` (the T2 Flashback Transaction backout) **requires minimal
supplemental logging**, and PK supplemental logging for reliable row identification. This is a
**database-wide redo change** (more redo generated, affects LogMiner/GoldenGate too), so it is
a deliberate DBA action gated as T3 — not something the backout wrapper flips on its own. The
`flashback_transaction.sh backout` precheck **stops** with a pointer here if it is OFF.

### Pre-flight checklist (plus universal list)
- [ ] Understand the cost: supplemental logging **increases redo volume**. Confirm FRA/redo
      sizing and any downstream LogMiner/GoldenGate impact with the team.
- [ ] Decide scope: **minimal** (required) and **PRIMARY KEY columns** (recommended for backout
      to identify rows). Some sites also add `UNIQUE` / `ALL` — only as required.
- [ ] On Data Guard, plan to verify the standby continues applying after the change.
- [ ] Approval token. Gate: `require_approval_token flashback supplemental-logging ...#supplemental-logging`.

### Inspect (read-only, safe — via `dba_ai_conn`)
```sql
SELECT supplemental_log_data_min,            -- expect YES or IMPLICIT for backout
       supplemental_log_data_pk,
       supplemental_log_data_ui,
       supplemental_log_data_all
  FROM v$database;
```

### Execution (STRUCTURAL — token required; AS SYSDBA or privileged connection)
```sql
-- Minimal (required by TRANSACTION_BACKOUT):
ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;
-- Primary-key columns (recommended so the backout can identify rows reliably):
ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (PRIMARY KEY) COLUMNS;
-- (Optional, only if a specific need: UNIQUE / FOREIGN KEY / ALL columns)
-- ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (UNIQUE) COLUMNS;
```
On RAC, the change is database-wide (no per-instance step). No restart is required; it takes
effect for transactions started after the statement commits — so only transactions committed
**after** enabling can be backed out.
> 19c and 23ai: **identical** syntax and semantics. **23ai delta:** none material for
> supplemental logging; note any observed difference in `version-notes.md`.

### Verification
```sql
SELECT supplemental_log_data_min, supplemental_log_data_pk FROM v$database;   -- YES / YES
```
- [ ] A test transaction committed after the change can be previewed via
      `scripts/flashback_transaction.sh report --xid <XID>` and backed out at T2.
- [ ] `log_event flashback supplemental-logging T3 false ok supp_min=YES supp_pk=YES ...`.

### Rollback / abort guidance
- To revert: `ALTER DATABASE DROP SUPPLEMENTAL LOG DATA (PRIMARY KEY) COLUMNS;` then
  `ALTER DATABASE DROP SUPPLEMENTAL LOG DATA;` (drop the additive ones before minimal).
  **Do not drop** it if LogMiner / GoldenGate / a logical standby depends on it — check first.
- Disabling does not affect transactions already captured; it only stops future supplemental
  data (so later transactions become non-backout-able).

---

## Cross-references & escalation

- **Reversible flashback (T1/T2)** — Flashback Query/Version Query, Flashback Table, Flashback
  Drop (undrop), Flashback Transaction (backout), restore point create/list/drop, FDA
  status/setup — live in this skill's `scripts/` and `sql/` (auto-executable at T2 with
  `--dry-run` default). Try those first; they are far less disruptive than a whole-DB rewind.
- **Whole-DB PITR, RECOVER TABLE, TSPITR, media/block recovery** belong to the
  **backup-and-recovery skill** (`references/.../backup-and-recovery/references/runbooks.md`).
  FLASHBACK DATABASE here is the fast in-window alternative to `#pitr`; when the flashback
  window does not reach the target, escalate to PITR/restore there.
- **Data Guard role transitions** (switchover/failover/reinstate) beyond the coordination note
  in §1 belong to the **HA / Data Guard skill** — cross-reference its runbooks; do not improvise.
- **Version deltas (19c vs 23ai)** noted inline are consolidated in `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**. If an
  agent is asked to "just flash back the database," the correct response is to print the
  relevant section, log `outcome=blocked code=6`, and wait for a human with a token.
