# Oracle DBA - Exadata / Engineered Systems: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / HA / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that applies a cell/switch/compute patch, rebuilds a
>   griddisk, sets a cell `IORMPLAN`, creates/resizes flash cache, or runs an ASM
>   rebalance for a rack expansion. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not patch, do not rebuild, do not rebalance.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step below
  explicitly says `AS SYSDBA`** (e.g. ASM `ALTER DISKGROUP`, `STARTUP`). When SYSDBA /
  SYSASM is required, the operator supplies that privileged connection **interactively**
  — never the default, never auto.
- **Host tools** (`patchmgr`, `dbnodeupdate`/`dbserver_backup`, `cellcli`, `dcli`,
  `exadcli`, `ahfctl`/`exachk`, `asmcmd`, `srvctl`, `crsctl`) authenticate with
  **OS / key-based SSH** set up out of band. **NEVER** put a password on any command line.
  `dcli -g <group> -l root` uses pre-shared keys; do not embed credentials.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv, env,
  files, or these runbooks. Placeholders like `<CELL_GROUP>`, `<PATCH_DIR>`,
  `<TARGET_VERSION>` are values you substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each significant
  event with `log_event exadata <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/exadata/exadata.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/exadata/exadata.log`
- **Approval gate (every section)**. Before any destructive step, the operator must pass a
  real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token exadata <task-id> \
    ".claude/skills/oracle-dba/exadata-engineered-systems/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill exadata -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/exadata-engineered-systems/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem Exadata (X7–X11M / Exadata
  Database Machine). Per-version / per-image deltas are called out inline and summarised
  in `references/version-notes.md`.
- **Read-only first.** The T1/T2 helpers do the safe part: `scripts/run_exachk.*` +
  `sql/exadata_health_summary.sql` (health), `scripts/cell_status.*` (cell LIST),
  `scripts/iorm_status.*` + `sql/iorm_status.sql` (IORM read), `scripts/patch_precheck.*`
  (patchmgr `-precheck`), `sql/smartscan_diagnostics.sql` / `sql/expansion_readiness.sql`.
  **Always run those and resolve findings before any procedure here.**

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded. Maintenance window agreed.
2. [ ] **Latest exachk run is clean** (or known exceptions documented): run
       `scripts/run_exachk.sh --silent` and review the report. Exadata best practice gates
       cell/switch/compute work on a recent exachk.
3. [ ] **AHF/TFA diagnostics baseline captured** (`ahfctl statusahf`; `tfactl diagcollect`
       on demand) so you can prove before/after state.
4. [ ] **Backups / redundancy verified**: RMAN backup current (cross-reference the
       backup-and-recovery skill); for cell/disk work, ASM is `NORMAL`/`HIGH` redundancy
       and a `GUARANTEED RESTORE POINT` or recent backup exists where relevant.
5. [ ] **ASM is healthy and idle**: no rebalance in flight unless this procedure is the
       rebalance (`SELECT * FROM v$asm_operation;`), all disks `ONLINE`/`NORMAL`
       (`scripts/cell_status.*`, `sql/expansion_readiness.sql`).
6. [ ] **Right targets**: triple-check the cell/switch/db-node group files
       (`cell_group`, `ibswitch_group`, `dbs_group`) — they decide which machines you
       touch. Acting on the wrong group is the classic Exadata catastrophe.
7. [ ] **Rolling vs non-rolling decided** (RAC/Data Guard topology aware). Rolling keeps
       the cluster up one node/cell at a time but is slower; non-rolling is faster but is
       a full outage. Confirm ASM redundancy supports taking a cell offline (HIGH or
       NORMAL with enough disks).
8. [ ] **Data Guard awareness**: prefer **standby-first** patching / changes; do not patch
       primary and standby simultaneously. Coordinate role with the HA/Data Guard skill.
9. [ ] **Rollback/abort plan open** in front of you (each section has one) and Oracle SR /
       vendor contact ready for cell hardware or firmware steps.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Exadata patching (cells / IB-RoCE switches / compute) | [`#exadata-patching`](#exadata-patching) | `patchmgr` apply, rolling reboots |
| 2 | Storage cell management (griddisk/celldisk/firmware) | [`#cell-management`](#cell-management) | `cellcli`/`dcli` ALTER/DROP/CREATE |
| 3 | IORM configuration (cell inter-DB / category plan) | [`#iorm-config`](#iorm-config) | `cellcli ALTER IORMPLAN`; DBRM plan DDL |
| 4 | Smart Scan / flash cache tuning (cell-side) | [`#flashcache-tuning`](#flashcache-tuning) | `cellcli ALTER FLASHCACHE`, attributes |
| 5 | Exadata expansion / rack scale-out | [`#expansion`](#expansion) | add cells/disks, ASM rebalance |

---

<a id="exadata-patching"></a>
## 1. Exadata patching — cells / IB-RoCE switches / compute nodes — TIER 3

**Anchor:** `#exadata-patching` · **task-id:** `exadata-patch-apply`

### When it applies
Apply a quarterly Exadata image/RU to the **storage cells**, the **RoCE/InfiniBand
switches**, and/or the **compute (database) nodes**, plus the Grid Infrastructure / RDBMS
homes. The non-destructive **precheck** is the T2 `scripts/patch_precheck.*`; the **apply**
(this section) reboots components and is destructive/outage-bearing → runbook only.

> Order matters. Oracle's recommended sequence for a full estate patch is generally:
> **(1) IB/RoCE switches → (2) storage cells → (3) compute nodes (DB) → (4) Grid Infra
> → (5) RDBMS homes + `datapatch`.** Patch the **standby site first** when Data Guard
> exists. Always follow the specific README/MOS note for the target image version.

### Pre-flight checklist (plus universal list)
- [ ] Target image version chosen; patch unzipped to `<PATCH_DIR>`; correct `patchmgr`
      shipped *inside that patch* (use the patch's own patchmgr, not an older one).
- [ ] `scripts/patch_precheck.sh --component cells|switch|compute --patch-dir <PATCH_DIR>
      --target-list <GROUP> --execute` ran clean for each component.
- [ ] Free space on cells (`/`, `/u01`) and db nodes; image staging space available.
- [ ] Rolling chosen and ASM redundancy validated (a cell going offline must not breach
      `asmdeactivationoutcome`): on each cell
      `cellcli -e LIST GRIDDISK ATTRIBUTES name,asmdeactivationoutcome` must show `Yes`.
- [ ] GI/CRS healthy (`crsctl check cluster -all`); no pending relocations.
- [ ] Approval token. Gate: `require_approval_token exadata exadata-patch-apply ...#exadata-patching`.

### Diagnostics / state capture (read-only, safe)
```bash
# Current image versions across the estate
dcli -g <CELL_GROUP> -l root "imageinfo -ver"          # cells
dcli -g <DBS_GROUP>  -l root "imageinfo -ver"          # compute nodes
# Switch firmware
dcli -g <IBSWITCH_GROUP> -l root "version"             # RoCE/IB switch firmware
# ASM deactivation safety (can each cell be taken offline without data loss?)
dcli -g <CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,asmdeactivationoutcome,asmmodestatus"
# GI / cluster
crsctl check cluster -all ; crsctl stat res -t | head -50
```
```sql
-- dba_ai_conn read-only: confirm ASM idle + redundancy before taking a cell offline
SELECT * FROM v$asm_operation;                         -- expect no rows
SELECT name, type, offline_disks FROM v$asm_diskgroup;  -- offline_disks = 0
```

### Execution (DESTRUCTIVE / outage-bearing — token required; run by a human)

> 19c vs 23ai: `patchmgr` mechanics are driven by the **Exadata image** version, not the
> RDBMS version, so the **cell/switch/compute commands are the same** whether the DB homes
> are 19c or 23ai. The **RDBMS-home** step differs only at `datapatch` (see end). Capture
> exact flags from the patch README for your image.

**A) RoCE/InfiniBand switch firmware (first):**
```bash
cd <PATCH_DIR>/patchmgr            # use the patchmgr shipped WITH the patch
# Precheck already done; APPLY:
./patchmgr -ibswitches <IBSWITCH_GROUP> -upgrade           # RoCE: -roce_switches on newer images
./patchmgr -ibswitches <IBSWITCH_GROUP> -verify_config     # post-verify
```

**B) Storage cells (rolling — cluster stays up):**
```bash
cd <PATCH_DIR>
# -rolling patches one cell at a time, offlining its griddisks, patching, reboot, resync.
./patchmgr -cells <CELL_GROUP> -reset_force                 # optional: clear prior state
./patchmgr -cells <CELL_GROUP> -cleanup
./patchmgr -cells <CELL_GROUP> -patch_check_prereq -rolling # final prereq (same as T2 precheck)
./patchmgr -cells <CELL_GROUP> -patch -rolling              # <-- THE APPLY (rolling)
# Non-rolling (full storage outage, faster) — ONLY in an agreed full outage:
# ./patchmgr -cells <CELL_GROUP> -patch
```
> During rolling cell patching, ASM automatically offlines/onlines that cell's griddisks
> and resyncs. **Wait for each cell's griddisks to return `ONLINE` and ASM resync to
> finish before the next** (patchmgr handles sequencing; do not interrupt).

**C) Compute / database nodes (dbnodeupdate via patchmgr):**
```bash
cd <PATCH_DIR>
# Back up the db node image first (rollback safety):
./patchmgr -dbnodes <DBS_GROUP> -backup -iso_repo <ISO_REPO> -target_version <TARGET_VERSION>
# Precheck then APPLY (rolling: one node at a time; relocates RAC services):
./patchmgr -dbnodes <DBS_GROUP> -precheck -iso_repo <ISO_REPO> -target_version <TARGET_VERSION>
./patchmgr -dbnodes <DBS_GROUP> -upgrade  -iso_repo <ISO_REPO> -target_version <TARGET_VERSION> -rolling
```

**D) Grid Infrastructure + RDBMS homes (OPatch/OPatchAuto; rolling on RAC):**
```bash
# GI + DB homes — use opatchauto from the GI home as root (rolling per node).
$ORACLE_HOME/OPatch/opatch version
opatchauto apply <PATCH_DIR>/<RU_SUBDIR> -oh <GRID_HOME>          # GI
opatchauto apply <PATCH_DIR>/<RU_SUBDIR> -oh <DB_HOME>           # RDBMS
```
Then apply the SQL changes to each database (this is the only RDBMS-version-sensitive step):
```bash
# 19c AND 23ai: datapatch is the same command; it loads the RU's SQL into the data dictionary.
$ORACLE_HOME/OPatch/datapatch -verbose
```
```sql
-- Verify the patch registry (dba_ai_conn). 19c & 23ai identical view.
SELECT patch_id, action, status, description
  FROM dba_registry_sqlpatch ORDER BY action_time DESC FETCH FIRST 10 ROWS ONLY;
```

### Verification
```bash
dcli -g <IBSWITCH_GROUP> -l root "version"               # switch firmware == target
dcli -g <CELL_GROUP> -l root "imageinfo -ver"            # cells == target image, status success
dcli -g <DBS_GROUP>  -l root "imageinfo -ver"            # db nodes == target
dcli -g <CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus" # all ONLINE
crsctl check cluster -all                                # cluster healthy
```
```sql
SELECT * FROM v$asm_operation;                           -- rebalance/resync finished (no rows)
SELECT inst_id, status FROM gv$instance;                 -- all instances OPEN
```
- [ ] Re-run `scripts/run_exachk.sh --silent`; confirm no new criticals vs the pre-patch baseline.
- [ ] `log_event exadata exadata-patch-apply T3 false ok component=<...> image=<TARGET_VERSION>`.

### Rollback / abort guidance
- **Switches**: `patchmgr -ibswitches <GROUP> -downgrade` reverts firmware if a switch fails post-checks.
- **Cells**: rolling apply is per-cell; if a cell fails, patchmgr stops — fix that cell
  (often `-cleanup` then re-run) before continuing. A bad cell image is reverted with
  `patchmgr -cells <GROUP> -rollback -rolling`. ASM keeps redundancy while one cell is out.
- **Compute nodes**: `patchmgr -dbnodes <GROUP> -rollback -iso_repo <ISO_REPO>` restores the
  pre-patch image from the `-backup` snapshot taken in step C.
- **GI/RDBMS**: `opatchauto rollback <PATCH_DIR>/<RU_SUBDIR> -oh <HOME>`, then
  `datapatch -verbose` again to roll back the SQL. Never leave binary and `datapatch`
  state mismatched.
- If anything is ambiguous on cell firmware or you see hardware-level errors, **STOP and
  open an Oracle SR** with the AHF/TFA bundle — do not force a cell through.

---

<a id="cell-management"></a>
## 2. Storage cell management (griddisk / celldisk / flashcache / firmware) — TIER 3

**Anchor:** `#cell-management` · **task-id:** `cell-management`

### When it applies
Structural changes to Exadata storage cells: drop/recreate **griddisks**, resize griddisks,
replace a failed **physical disk**, re-create **celldisks**, change cell attributes, or
isolate a cell for maintenance. The **read-only LIST** view is the T1 `scripts/cell_status.*`;
every CREATE/ALTER/DROP here is destructive → runbook only.

> Golden rule: **never drop a griddisk while its ASM disk is still in use without first
> taking the ASM disk/cell offline cleanly and confirming redundancy.** Dropping griddisks
> backing an in-use ASM disk group can lose data if redundancy is already degraded.

### Pre-flight checklist (plus universal list)
- [ ] Identify the exact cell + griddisk/celldisk names (`scripts/cell_status.sh --detail`).
- [ ] ASM redundancy is intact and the group can lose this cell:
      `cellcli -e LIST GRIDDISK ATTRIBUTES name,asmdeactivationoutcome` shows `Yes`
      (i.e. taking it offline will NOT cause force-dismount/data loss).
- [ ] For a **failed physical disk**: confirm predictive/peer failure in
      `LIST PHYSICALDISK WHERE diskType=...` and that the replacement disk is on site.
- [ ] Recent RMAN backup verified (cross-reference backup skill); ASM is the only data
      protection during the change.
- [ ] Approval token. Gate: `require_approval_token exadata cell-management ...#cell-management`.

### Diagnostics (read-only, safe)
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST CELL DETAIL"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,size,status,asmmodestatus,asmdeactivationoutcome"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST PHYSICALDISK ATTRIBUTES name,status,physicalSerial,errorCount"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST ALERTHISTORY WHERE severity='critical'"
```
```sql
-- dba_ai_conn read-only: which ASM disks map to this cell; current op state
SELECT g.name dg, d.name disk, d.path, d.mode_status, d.state
  FROM v$asm_disk d JOIN v$asm_diskgroup g ON g.group_number=d.group_number
 WHERE d.path LIKE '%<CELL_NAME>%' ORDER BY dg, disk;
SELECT * FROM v$asm_operation;
```

### Execution (DESTRUCTIVE — token required; run by a human)

> 19c & 23ai: cellcli/ASM commands are **image-driven and identical** across both RDBMS
> releases. The only release nuance is ASM compatibility attributes (see `#expansion`).

**A) Take a cell offline for maintenance (rolling, redundancy-safe):**
```sql
-- AS SYSASM on the ASM/+ASM instance (interactive). Offline this cell's disks gracefully.
ALTER DISKGROUP <DG> OFFLINE DISKS IN FAILGROUP <CELL_FAILGROUP>;
-- ASM keeps the group mounted using the mirror copies on other cells.
```
```bash
# Now safe to inactivate the griddisks on that cell:
cellcli -e ALTER GRIDDISK ALL INACTIVE
cellcli -e LIST GRIDDISK ATTRIBUTES name,status               # expect 'inactive'
```

**B) Replace a failed physical disk (most common cell task):**
```bash
# 1) Confirm the disk is ready to pull (status not 'normal'; service LED on):
cellcli -e LIST PHYSICALDISK WHERE diskType=HardDisk AND status LIKE '%fail%' DETAIL
cellcli -e ALTER PHYSICALDISK <disk_name> SERVICELED ON
# 2) Physically swap the disk (hardware). Exadata AUTO-recreates celldisk/griddisks and
#    ASM AUTO-adds the new griddisks back when 'autoManageMode' is on (default). Verify:
cellcli -e LIST PHYSICALDISK <new_disk_name> DETAIL              # status 'normal'
cellcli -e LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus    # back to ONLINE
```
```sql
-- ASM rebalance kicks off automatically; watch it complete (AS SYSASM or dba_ai_conn read):
SELECT * FROM v$asm_operation;                                  -- runs then empties
```

**C) Drop and recreate griddisks (resize / reprovision — DATA-DESTRUCTIVE):**
```sql
-- AS SYSASM: first cleanly DROP the ASM disks (with rebalance) so data migrates off.
ALTER DISKGROUP <DG> DROP DISKS IN FAILGROUP <CELL_FAILGROUP> REBALANCE POWER 4;
-- WAIT for rebalance to finish (v$asm_operation empty) BEFORE dropping griddisks.
```
```bash
cellcli -e DROP GRIDDISK ALL PREFIX=<PREFIX>                    # only after ASM drop+rebalance done
# Recreate at the new size:
cellcli -e CREATE GRIDDISK ALL PREFIX=<PREFIX>, size=<NEW_SIZE>
```
```sql
-- AS SYSASM: add the new griddisks back to ASM and rebalance in.
ALTER DISKGROUP <DG> ADD DISK '<o/.../<PREFIX>_CD_*>' REBALANCE POWER 4;
```

**D) Bring the cell back online (after A or maintenance):**
```bash
cellcli -e ALTER GRIDDISK ALL ACTIVE
```
```sql
-- AS SYSASM: online the disks; ASM resyncs only the changed extents (fast).
ALTER DISKGROUP <DG> ONLINE DISKS IN FAILGROUP <CELL_FAILGROUP>;
```

### Verification
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus" # ONLINE/SYNCED
dcli -g <CELL_GROUP> -l root "cellcli -e LIST PHYSICALDISK ATTRIBUTES name,status"           # all 'normal'
```
```sql
SELECT name, state, offline_disks FROM v$asm_diskgroup;          -- mounted, 0 offline
SELECT * FROM v$asm_operation;                                   -- rebalance finished
SELECT * FROM v$asm_disk WHERE mode_status <> 'ONLINE';          -- expect no rows
```
- [ ] `scripts/cell_status.sh` reports no findings; exachk re-run clean.
- [ ] `log_event exadata cell-management T3 false ok ...`.

### Rollback / abort guidance
- **Offline (A) / inactivate**: fully reversible — `ALTER GRIDDISK ALL ACTIVE` +
  `ALTER DISKGROUP ... ONLINE DISKS` brings the cell back; ASM resyncs. Safe to abort.
- **Disk replacement (B)**: if auto-management is off or the new disk is wrong, the ASM
  disks simply stay offline until corrected; data is intact on mirrors. Re-seat / RMA.
- **Drop/recreate (C) is the dangerous one**: once you `DROP GRIDDISK`, the data on those
  griddisks is gone — that is why step C requires ASM to have already migrated all extents
  off (rebalance complete, redundancy intact) FIRST. If rebalance had not finished, **do
  not proceed**; if you proceeded and a group went into force-dismount, recover from RMAN
  (backup-and-recovery skill `#media-recover`).
- For any hardware/firmware uncertainty, **STOP and open an Oracle SR** with AHF/TFA.

---

<a id="iorm-config"></a>
## 3. IORM configuration — cell inter-DB / category plan (+ DBRM plan DDL) — TIER 3

**Anchor:** `#iorm-config` · **task-id:** `iorm-config`

### When it applies
Configure the **cell-side IO Resource Manager plan** (`cellcli ALTER IORMPLAN` — the
inter-database and category plan that all cells enforce), and/or **create/alter the in-DB
DBRM plan DEFINITION** that those shares reference. The read-only IORM picture is the T1
`scripts/iorm_status.*`; **activating** an *existing* DBRM plan is the T2
`scripts/dbrm_plan_apply.*`. This section is for **defining/changing the plans themselves**,
which reshapes I/O priorities estate-wide → runbook only.

> Why T3: a wrong IORM/DBRM plan can starve a critical database of I/O across the whole
> rack, or let a runaway consolidate tenant dominate flash and disk. Changes are global and
> take effect immediately on all cells.

### Pre-flight checklist (plus universal list)
- [ ] Current cell IORMPLAN and in-DB DBRM plan captured (`scripts/iorm_status.sh --detail`).
- [ ] New plan reviewed with workload owners; shares/limits sum sanely; objective chosen
      (`auto` | `balanced` | `high_throughput` | `low_latency`).
- [ ] Maintenance/observation window agreed to watch for I/O starvation after the change.
- [ ] Approval token. Gate: `require_approval_token exadata iorm-config ...#iorm-config`.

### Diagnostics (read-only, safe)
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST IORMPLAN DETAIL"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST METRICCURRENT WHERE objectType='IORM_DATABASE'"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST METRICCURRENT WHERE objectType='IORM_CATEGORY'"
```
```sql
-- in-DB DBRM picture (dba_ai_conn read-only): sql/iorm_status.sql does this in full
SELECT name, is_top_plan, con_id FROM v$rsrc_plan ORDER BY con_id;
SELECT plan, group_or_subplan, mgmt_p1, utilization_limit FROM dba_rsrc_plan_directives ORDER BY plan;
```

### Execution (DESTRUCTIVE to I/O priorities — token required; run by a human)

> 19c & 23ai: `cellcli ALTER IORMPLAN` syntax is image-driven and identical. The in-DB
> `DBMS_RESOURCE_MANAGER` API is identical across both RDBMS releases. In 23ai (CDB-only)
> use the **CDB resource plan** (`DBMS_RESOURCE_MANAGER.CREATE_CDB_PLAN*`) for PDB shares;
> in 19c multitenant the same CDB-plan API applies.

**A) Cell inter-database IORM plan (per-database I/O shares + flash/limits):**
```bash
# Set the objective + a db plan. Run on ALL cells (dcli). Example: 3 databases by share.
dcli -g <CELL_GROUP> -l root "cellcli -e ALTER IORMPLAN objective='auto'"
dcli -g <CELL_GROUP> -l root "cellcli -e \"ALTER IORMPLAN dbplan=( \
  (name=PROD, share=8, limit=100, flashcache=on, flashlog=on), \
  (name=REPORT, share=2, limit=40, flashcache=on), \
  (name=other, share=1, limit=20) )\""
dcli -g <CELL_GROUP> -l root "cellcli -e LIST IORMPLAN DETAIL"     # verify all cells match
```

**B) Cell category plan (cross-database workload categories):**
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e \"ALTER IORMPLAN catplan=( \
  (name=OLTP, level=1, allocation=70), \
  (name=BATCH, level=2, allocation=70), \
  (name=other, level=3, allocation=100) )\""
```

**C) Create/alter the in-DB DBRM plan definition (consumer-group shares):**
```sql
-- AS the DBA connection (dba_ai_conn with RESOURCE_MANAGER privs), build a pending area.
BEGIN
  DBMS_RESOURCE_MANAGER.CREATE_PENDING_AREA();
  DBMS_RESOURCE_MANAGER.CREATE_PLAN(plan => 'EXADATA_DAY_PLAN', comment => 'Exadata day plan');
  DBMS_RESOURCE_MANAGER.CREATE_CONSUMER_GROUP(consumer_group => 'OLTP_CG', comment => 'OLTP');
  DBMS_RESOURCE_MANAGER.CREATE_CONSUMER_GROUP(consumer_group => 'BATCH_CG', comment => 'Batch');
  DBMS_RESOURCE_MANAGER.CREATE_PLAN_DIRECTIVE(plan=>'EXADATA_DAY_PLAN', group_or_subplan=>'OLTP_CG',
     mgmt_p1 => 80);
  DBMS_RESOURCE_MANAGER.CREATE_PLAN_DIRECTIVE(plan=>'EXADATA_DAY_PLAN', group_or_subplan=>'BATCH_CG',
     mgmt_p1 => 20);
  DBMS_RESOURCE_MANAGER.CREATE_PLAN_DIRECTIVE(plan=>'EXADATA_DAY_PLAN', group_or_subplan=>'OTHER_GROUPS',
     mgmt_p1 => 0, mgmt_p2 => 100);   -- mandatory OTHER_GROUPS directive
  DBMS_RESOURCE_MANAGER.VALIDATE_PENDING_AREA();
  DBMS_RESOURCE_MANAGER.SUBMIT_PENDING_AREA();
END;
/
```
Then **activate** the plan with the T2 helper (reversible) rather than by hand:
```bash
scripts/dbrm_plan_apply.sh --plan EXADATA_DAY_PLAN --execute
```

### Verification
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST IORMPLAN DETAIL"    # identical, status active on every cell
```
```sql
SELECT name, is_top_plan FROM v$rsrc_plan;                        -- new plan active
SELECT name, active_sessions, cpu_wait_time FROM v$rsrc_consumer_group ORDER BY active_sessions DESC;
-- watch IORM metrics for starvation over the observation window (cellcli LIST METRICHISTORY).
```
- [ ] No database is being starved (review `LIST METRICCURRENT` IORM wait metrics).
- [ ] `log_event exadata iorm-config T3 false ok ...`.

### Rollback / abort guidance
- **Cell IORMPLAN** is fully reversible: re-apply the previous `dbplan`/`catplan`/`objective`
  captured in pre-flight, or clear with `cellcli -e ALTER IORMPLAN objective='', dbplan=''`
  to revert to no IORM throttling.
- **In-DB DBRM plan**: switching back is the reversible T2 path — `scripts/dbrm_plan_apply.sh
  --plan <PREVIOUS_PLAN> --execute` (or `--plan ''` then set
  `RESOURCE_MANAGER_PLAN=''`). Dropping a plan **definition** (`DELETE_PLAN`) is itself a
  structural change — only after confirming nothing references it.
- If a change starves a critical DB, **immediately** set the cell objective to `'low_latency'`
  or revert the dbplan; effect is instant on all cells.

---

<a id="flashcache-tuning"></a>
## 4. Smart Scan / flash cache tuning (cell-side) — TIER 3

**Anchor:** `#flashcache-tuning` · **task-id:** `flashcache-tuning`

### When it applies
Change **cell-side Smart Flash Cache** sizing/mode or flash log: re-create flash cache in
**WriteBack vs WriteThrough** mode, resize it, drop/recreate after carving flash for a
flash grid disk, or change celldisk flash allocation. The read-only diagnostics are
`sql/smartscan_diagnostics.sql`; the in-DB segment hint (`CELL_FLASH_CACHE KEEP/NONE`) is
the **reversible T2** `scripts/flashcache_hint.*`. **Re-creating/resizing the flash cache
on the cells is destructive** (drops cached data, briefly removes flash acceleration) →
runbook only.

> WriteBack flash cache holds dirty blocks not yet on disk — dropping it in WriteBack mode
> without flushing first can lose recent writes. ALWAYS flush before dropping.

### Pre-flight checklist (plus universal list)
- [ ] Confirm current flash cache mode/size: `scripts/cell_status.sh --detail` /
      `cellcli -e LIST FLASHCACHE DETAIL`, `LIST CELL ATTRIBUTES flashCacheMode`.
- [ ] If WriteBack: plan to **flush** dirty blocks to disk before any drop/resize.
- [ ] Rolling (one cell at a time) so the rack keeps flash acceleration on the others.
- [ ] Approval token. Gate: `require_approval_token exadata flashcache-tuning ...#flashcache-tuning`.

### Diagnostics (read-only, safe)
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST FLASHCACHE DETAIL"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST CELL ATTRIBUTES name,flashCacheMode"
dcli -g <CELL_GROUP> -l root "cellcli -e LIST METRICCURRENT WHERE name LIKE 'FC_%'"   # flash cache hit/io metrics
```
```sql
-- offload + flash effectiveness (dba_ai_conn): sql/smartscan_diagnostics.sql does this fully
SELECT name, ROUND(value/1073741824,2) gb FROM v$sysstat
 WHERE name IN ('cell flash cache read hits',
                'cell physical IO bytes saved by storage index',
                'cell physical IO interconnect bytes returned by smart scan');
```

### Execution (DESTRUCTIVE to cached data — token required; run by a human, ONE cell at a time)

> 19c & 23ai: cellcli flash cache commands are image-driven and identical. Persistent
> Storage Index / columnar flash cache behaviour improves with newer images but the
> management commands are unchanged.

**A) Switch flash cache mode (WriteThrough <-> WriteBack), rolling per cell:**
```bash
# On ONE cell at a time (repeat for each). Flush first if currently WriteBack.
cellcli -e ALTER FLASHCACHE ALL FLUSH                      # flush dirty blocks to disk (WriteBack)
cellcli -e LIST FLASHCACHE ATTRIBUTES name,flushstatus     # wait until 'Completed'
cellcli -e DROP FLASHCACHE
# change the mode at the cell level:
cellcli -e ALTER CELL flashCacheMode=writeback             # or writethrough
cellcli -e CREATE FLASHCACHE ALL                           # recreate using all flash celldisks
cellcli -e LIST FLASHCACHE DETAIL                          # verify size/mode
```

**B) Resize flash cache (carve flash for a flash grid disk, etc.):**
```bash
cellcli -e ALTER FLASHCACHE ALL FLUSH                      # if WriteBack
cellcli -e DROP FLASHCACHE
cellcli -e CREATE FLASHCACHE ALL size=<NEW_SIZE>           # leaves remaining flash for flashdisks
```

**C) In-DB segment pin (do this with the T2 helper, not by hand):**
```bash
# Reversible: pin a hot small table in flash, or release it.
scripts/flashcache_hint.sh --owner <OWNER> --table <TABLE> --mode KEEP --execute
scripts/flashcache_hint.sh --owner <OWNER> --table <TABLE> --mode DEFAULT --execute   # revert
```

### Verification
```bash
dcli -g <CELL_GROUP> -l root "cellcli -e LIST FLASHCACHE ATTRIBUTES name,status,size,flushstatus"  # normal
dcli -g <CELL_GROUP> -l root "cellcli -e LIST CELL ATTRIBUTES name,flashCacheMode"                 # expected mode
```
```sql
-- after a warm-up period, confirm hit rate / offload recovered
SELECT name, value FROM v$sysstat WHERE name = 'cell flash cache read hits';
```
- [ ] Flash hit rate and Smart Scan offload recover to baseline after warm-up.
- [ ] `log_event exadata flashcache-tuning T3 false ok ...`.

### Rollback / abort guidance
- Recreating flash cache only **empties the cache** (it re-warms automatically); no
  persistent data is lost **provided you flushed WriteBack first**. To revert mode, repeat
  step A with the previous `flashCacheMode`.
- **If you dropped a WriteBack flash cache WITHOUT flushing** and writes were lost, the DB
  may report block issues — escalate to backup-and-recovery `#block-recover` / `#media-recover`
  and open an Oracle SR. This is exactly why the FLUSH step is mandatory.
- The in-DB segment hint is fully reversible (`--mode DEFAULT`); it never risks data.

---

<a id="expansion"></a>
## 5. Exadata expansion / rack scale-out — TIER 3

**Anchor:** `#expansion` · **task-id:** `expansion`

### When it applies
Add capacity to an Exadata Database Machine: add **storage cells** (storage expansion) or
**compute nodes**, or add disks, then extend the ASM disk groups and **rebalance**. The
in-DB readiness facts are the T1 `sql/expansion_readiness.sql` (run it first); the physical
add + ASM `ADD DISK` + rebalance is destructive/long-running → runbook only.

> The data-migration step is an **ASM rebalance**, which is I/O-heavy and runs for hours.
> It is online but competes with the workload — schedule and choose `POWER` carefully.

### Pre-flight checklist (plus universal list)
- [ ] `sql/expansion_readiness.sql` reviewed: per-disk-group headroom, balance/skew, no
      rebalance already running, `asm_power_limit`, and **compatibility attributes**.
- [ ] New cells/nodes **patched to the SAME image version** as the existing rack BEFORE
      joining (patch them first per `#exadata-patching`).
- [ ] ASM `compatible.asm` / `compatible.rdbms` on existing disk groups are **>=** what the
      new-generation cells require; `cell.smart_scan_capable=TRUE` set as on existing groups.
- [ ] Network: new cells/nodes cabled into the RoCE/IB fabric and reachable
      (`cellcli -e LIST CELL`, fabric verify).
- [ ] Rebalance window agreed; chosen `POWER` balances speed vs workload impact.
- [ ] Approval token. Gate: `require_approval_token exadata expansion ...#expansion`.

### Diagnostics (read-only, safe)
```sql
-- dba_ai_conn read-only: sql/expansion_readiness.sql covers all of this in full
SELECT name, type, ROUND(total_mb/1024,1) total_gb, ROUND(free_mb/1024,1) free_gb FROM v$asm_diskgroup;
SELECT * FROM v$asm_operation;                                  -- must be empty before starting
SELECT g.name dg, a.name attr, a.value FROM v$asm_attribute a
  JOIN v$asm_diskgroup g ON g.group_number=a.group_number
 WHERE a.name IN ('compatible.asm','compatible.rdbms','cell.smart_scan_capable','au_size');
```
```bash
# New cells present + griddisks created at matching prefix/size:
dcli -g <NEW_CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,size,status"
dcli -g <NEW_CELL_GROUP> -l root "imageinfo -ver"               # must match existing rack image
```

### Execution (STRUCTURAL / long-running — token required; run by a human)

> 19c & 23ai: ASM `ALTER DISKGROUP ... ADD DISK ... REBALANCE` is identical. The only
> version nuance is the minimum `compatible.*` attributes the new hardware generation
> requires (raise them FIRST if needed — raising is one-way; see version-notes).

**A) Create matching griddisks on the new cells (if not auto-created):**
```bash
# On each NEW cell: create celldisks then griddisks with the SAME prefix/size as existing.
dcli -g <NEW_CELL_GROUP> -l root "cellcli -e CREATE CELLDISK ALL"
dcli -g <NEW_CELL_GROUP> -l root "cellcli -e CREATE GRIDDISK ALL PREFIX=DATA, size=<MATCHING_SIZE>"
dcli -g <NEW_CELL_GROUP> -l root "cellcli -e CREATE GRIDDISK ALL PREFIX=RECO, size=<MATCHING_SIZE>"
```

**B) (If required) raise ASM compatibility BEFORE adding new-gen disks:**
```sql
-- AS SYSASM (interactive). One-way; do only if pre-flight showed it is needed.
ALTER DISKGROUP DATA SET ATTRIBUTE 'compatible.asm'='19.0.0.0';     -- >= as required
ALTER DISKGROUP DATA SET ATTRIBUTE 'compatible.rdbms'='19.0.0.0';
```

**C) Add the new griddisks to the disk groups + rebalance (the data migration):**
```sql
-- AS SYSASM (interactive). Add all new griddisks; ASM spreads data and balances.
ALTER DISKGROUP DATA ADD DISK 'o/*/DATA_CD_*_<newcell1>', 'o/*/DATA_CD_*_<newcell2>'
  REBALANCE POWER 8;                       -- choose POWER per workload tolerance
ALTER DISKGROUP RECO ADD DISK 'o/*/RECO_CD_*_<newcell1>', 'o/*/RECO_CD_*_<newcell2>'
  REBALANCE POWER 8;
-- Monitor until complete:
SELECT group_number, operation, state, power, sofar, est_work, est_minutes FROM v$asm_operation;
```

**D) (Compute-node expansion) add the node to GI + extend the cluster:**
```bash
# After OS/GI prep on the new node, add it to the cluster (run from an existing node):
$GRID_HOME/addnode/addnode.sh -silent "CLUSTER_NEW_NODES={<newnode>}" \
  "CLUSTER_NEW_VIRTUAL_HOSTNAMES={<newnode-vip>}"
$GRID_HOME/root.sh                              # on the new node, as root
# then extend the DB home + add the instance with srvctl / dbca per standards.
```

### Verification
```sql
SELECT name, type, ROUND(total_mb/1024,1) total_gb, ROUND(free_mb/1024,1) free_gb FROM v$asm_diskgroup; -- larger
SELECT * FROM v$asm_operation;                  -- rebalance COMPLETED (no rows)
SELECT g.name dg,
       ROUND(MAX((d.total_mb-d.free_mb)/NULLIF(d.total_mb,0)*100)
           - MIN((d.total_mb-d.free_mb)/NULLIF(d.total_mb,0)*100),1) skew_pct
  FROM v$asm_disk d JOIN v$asm_diskgroup g ON g.group_number=d.group_number
 WHERE d.group_number>0 GROUP BY g.name;        -- low skew => well balanced
```
```bash
dcli -g <ALL_CELL_GROUP> -l root "cellcli -e LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus" # all ONLINE
crsctl stat res -t                              # new node/instance up (compute expansion)
```
- [ ] Re-run `scripts/run_exachk.sh --silent`; topology recognised, no new criticals.
- [ ] `log_event exadata expansion T3 false ok added=<cells|nodes> ...`.

### Rollback / abort guidance
- **Before `ADD DISK`**: the new griddisks are not yet in use — just leave them or drop them
  on the cells; nothing in the live groups changed.
- **During rebalance**: you can pause/slow it (`ALTER DISKGROUP ... REBALANCE POWER 1`) or
  reverse the addition with `ALTER DISKGROUP ... DROP DISK ... REBALANCE POWER n` (ASM
  migrates data back off the new disks). Always let a drop-rebalance finish before
  physically removing hardware.
- **`compatible.*` is one-way** — it cannot be lowered. If raised in error, the only path
  back is recreating the disk group from backup; this is why step B is gated on pre-flight
  showing it is actually required.
- For compute-node add failures, `deletenode` the half-added node and retry after fixing
  the OS/GI prerequisite; existing nodes are unaffected.

---

## Cross-references & escalation

- **Read-only / reversible Exadata tasks (T1/T2)** — exachk + in-DB health, cell LIST
  status, IORM read, patchmgr precheck, DBRM-plan activate, flash-cache segment hint,
  Smart Scan / expansion-readiness diagnostics — live in this skill's `scripts/` and
  `sql/` (auto-executable; T2 with `--dry-run` default). Run them first.
- **RMAN backup/restore** that these procedures depend on (cell rebuild safety net, post
  cell-management VALIDATE) belongs to the **backup-and-recovery skill**; cross-reference
  `#media-recover` / `#block-recover` if a cell change ever endangers data.
- **GI/RAC clusterware, Data Guard role transitions, and RDBMS upgrade** beyond the patch
  steps here belong to the **RAC/HA**, **Data Guard**, and **patching/upgrades** skills —
  cross-reference them; do not improvise cluster or role changes in this skill.
- **Version deltas (19c vs 23ai + Exadata image)** noted inline are consolidated in
  `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is asked to "just patch the cells" / "rebuild the griddisk" / "rebalance the
  rack," the correct response is to print the relevant section, log `outcome=blocked
  code=6`, and wait for a human with a token. **When in doubt, runbook.**
