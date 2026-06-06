# Oracle DBA - Data Guard / Disaster Recovery: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / RECOVERY / HA / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs switchover, failover, reinstate,
>   standby build/rebuild, FSFO config, snapshot conversion, or cascaded-standby
>   build. By design. (The only Data Guard scripts that self-execute are the **T1**
>   read-only status reports and the **T2** reversible Active Data Guard open-mode
>   toggle - see the skill's `scripts/`.)
> - Each runbook requires a **human-supplied approval token / change ticket** at
>   runtime, enforced by `require_approval_token` (Bash) / `Require-ApprovalToken`
>   (PowerShell) from `_common/scripts/lib.{sh,ps1}`.
> - Workflow: **a human operator reads the runbook, completes the pre-flight
>   checklist, obtains an approval token, then runs the exact commands by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not switch over, do not fail over.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`** (role transitions genuinely need SYSDBA for
  `STARTUP MOUNT`, `ALTER DATABASE ... SWITCHOVER/FAILOVER`, `OPEN RESETLOGS`, etc.).
  When SYSDBA is required, the operator supplies that privileged connection
  **interactively** - it is never the default and never auto-executed.
- **Host tools - `dgmgrl`, `rman`, `srvctl`, `sqlplus`** - run on the host and
  **cannot** go through the SQLcl MCP server (it is restricted to in-DB SQL/PL-SQL,
  no host commands). They are executed by a human operator from a shell, and would
  later be fronted by a guarded `oracle-dba-ops` MCP. **`dgmgrl`** connects with
  `/` (OS auth) or a **wallet-backed alias**; **never** put `sys/password@db` on the
  command line. **`rman`** connects `target /` (OS/wallet auth) - never a literal
  password.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<PRIMARY_DB_UNIQUE_NAME>` are
  values you substitute, not secrets. The Data Guard **redo transport password**
  (the SYS/`redo_transport_user` password that must match across primary+standbys)
  lives in the password file / wallet - copy the **password file**, do not type the
  password.
- **Logging**: when an operator drives one of these from a wrapper, log each
  significant event with `log_event data-guard <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/data-guard/data-guard.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/data-guard/data-guard.log`
- **Approval gate (every section).** Before any role-changing / structural step,
  the operator must pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token data-guard <task-id> \
    ".claude/skills/oracle-dba/data-guard-disaster-recovery/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill data-guard -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/data-guard-disaster-recovery/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are
  called out inline and summarised in `references/version-notes.md`.

### Standard placeholders (substitute everywhere below)

| Placeholder | Meaning | Example |
|-------------|---------|---------|
| `<PRIMARY>` / `<PRIMARY_DBUN>` | primary `db_unique_name` | `chicago` |
| `<STANDBY>` / `<STANDBY_DBUN>` | standby `db_unique_name` | `boston` |
| `<DB_NAME>` | the shared `db_name` (DBID) | `prod` |
| `<PRIMARY_HOST>` / `<STANDBY_HOST>` | host names | `pri01` / `sby01` |
| `<TNS_PRIMARY>` / `<TNS_STANDBY>` | TNS aliases that resolve to each DB | |
| `<ORACLE_HOME>` / `<ORACLE_SID>` | environment | |
| `<DG_OBSERVER_HOST>` | a 3rd host for the FSFO observer | |

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded. Maintenance /
       downtime window confirmed with stakeholders. For zero-data-loss transitions,
       confirm the window allows a clean drain.
2. [ ] **Direction is understood**: which DB is currently **primary**, which is
       **standby**, and what the END STATE must be. Recovering/transitioning the
       wrong DB is the classic catastrophe.
3. [ ] **Run the read-only readiness report FIRST** on both sites:
       `scripts/dg_status.sh all` and `sql/dg_config_check.sql` via `dba_ai_conn`.
       Capture role, open_mode, protection mode, apply/transport lag, gaps.
4. [ ] **Broker vs manual** decided. If `dataguard_broker=TRUE`, use **`dgmgrl`**
       for transitions (it orchestrates both sides). **Do not mix** manual
       `ALTER DATABASE ... SWITCHOVER` with an active broker - it confuses the
       configuration. If the broker is in use, drive transitions through it.
5. [ ] **Backups current & valid** on the primary (a standby is not a substitute
       for backups). Note current SCN/time; for destructive steps take a guaranteed
       restore point where flashback is on.
6. [ ] **Free space** confirmed: FRA / `db_recovery_file_dest`, archive dest,
       flashback logs, and any staging/auxiliary area for a rebuild.
7. [ ] **Connectivity** both ways: `tnsping <TNS_PRIMARY>` / `tnsping <TNS_STANDBY>`
       succeed from BOTH hosts; listener has the static `_DGMGRL`/service entries
       needed for restart during role change. Password files match (same SYS / redo
       transport password) across primary and all standbys.
8. [ ] **Apply is caught up / gap-free** before any switchover or FSFO enable
       (`apply lag` ~ 0, no rows in `V$ARCHIVE_GAP`). For **failover** you accept
       whatever redo reached the standby (data loss = un-applied redo).
9. [ ] **Multitenant**: 19c+ is CDB-by-default; **23ai is CDB-only**. Data Guard
       operates at the **CDB** level; PDBs follow the CDB role. Note PDB open states
       to restore after the transition.
10. [ ] **Rollback/abort plan** from this section open in front of you. For a
        planned switchover the rollback is "switch back". For a **failover** the old
        primary must be **reinstated** (or rebuilt) - see `#reinstate`.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Data Guard setup / configuration | [`#dg-setup`](#dg-setup) | create physical standby + broker |
| 2 | Failover operation | [`#failover`](#failover) | promote standby after primary loss |
| 3 | Reinstate failed primary | [`#reinstate`](#reinstate) | flashback + reinstate old primary as standby |
| 4 | Standby database build / rebuild | [`#standby-build`](#standby-build) | (re)create standby from active duplicate |
| 5 | Active Data Guard setup | [`#active-dg`](#active-dg) | real-time query architecture |
| 6 | Fast-Start Failover (FSFO) configuration | [`#fsfo`](#fsfo) | automatic failover + observer |
| 7 | Snapshot standby conversion | [`#snapshot-standby`](#snapshot-standby) | convert to/from snapshot standby |
| 8 | Cascaded standby setup | [`#cascaded-standby`](#cascaded-standby) | standby-of-a-standby (terminal apply) |

---

<a id="dg-setup"></a>
## 1. Data Guard setup / configuration - TIER 3

**Anchor:** `#dg-setup` · **task-id:** `dg-setup`

### When it applies
Stand up a new **physical standby** for an existing primary and (recommended) place
it under the **Data Guard broker**. This is structural: it changes primary
parameters (`log_archive_config`, redo transport dest), creates a second database,
and starts redo transport + apply.

### Pre-flight checklist (plus universal list)
- [ ] Primary in **ARCHIVELOG** + **FORCE LOGGING**; **FLASHBACK** recommended
      (mandatory if you ever want auto-reinstate after failover). Verify with
      `sql/dg_config_check.sql` (look for `KEYVAL archivelog=PASS`,
      `force_logging=PASS`).
- [ ] **`db_unique_name`** chosen and **distinct** for the standby; same `db_name`.
- [ ] **Standby redo logs (SRLs)** plan: count = (online groups per thread + 1),
      same size as the largest online redo log, on every thread - on **both** sites.
- [ ] **Password file** copied from primary to standby host (so SYS/redo transport
      password matches). **Static listener** entries for `<DBUN>_DGMGRL` on both
      hosts (needed for broker restarts).
- [ ] Storage layout decided: same paths (clone) or `db_file_name_convert` /
      `log_file_name_convert` if paths differ. OMF/ASM simplifies this.
- [ ] Net naming: `<TNS_PRIMARY>` and `<TNS_STANDBY>` resolve from both hosts.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-setup ...#dg-setup`.

### Step 0 - Read-only assessment (safe)
```bash
scripts/dg_status.sh all            # role/mode/lag/broker on the current primary
```
```sql
-- via dba_ai_conn on the PRIMARY (read-only)
@sql/dg_config_check.sql            -- prints PASS/FAIL readiness KEYVALs
```

### Step 1 - Prepare the PRIMARY (one-time, low-risk but logged; SYSDBA)
> 19c & 23ai: **identical**.
```sql
-- AS SYSDBA on the primary (interactive privileged session)
ALTER DATABASE FORCE LOGGING;
-- ARCHIVELOG (if not already): requires a bounce
--   SHUTDOWN IMMEDIATE; STARTUP MOUNT; ALTER DATABASE ARCHIVELOG; ALTER DATABASE OPEN;
ALTER DATABASE FLASHBACK ON;        -- recommended (enables auto-reinstate later)

-- Add standby redo logs on the PRIMARY too (so it can receive redo after a switchover).
-- One MORE group per thread than online logs, same size. Repeat per group/thread:
ALTER DATABASE ADD STANDBY LOGFILE THREAD 1 SIZE 1024M;   -- adjust size to match online redo

-- Data Guard init params on the PRIMARY:
ALTER SYSTEM SET log_archive_config='DG_CONFIG=(<PRIMARY>,<STANDBY>)' SCOPE=BOTH;
ALTER SYSTEM SET log_archive_dest_2=
  'SERVICE=<TNS_STANDBY> ASYNC NOAFFIRM VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE)
   DB_UNIQUE_NAME=<STANDBY>' SCOPE=BOTH;
ALTER SYSTEM SET log_archive_dest_state_2='ENABLE' SCOPE=BOTH;
ALTER SYSTEM SET fal_server='<TNS_STANDBY>' SCOPE=BOTH;
ALTER SYSTEM SET standby_file_management='AUTO' SCOPE=BOTH;
-- if paths differ on standby:
-- ALTER SYSTEM SET db_file_name_convert='<pri_path>','<sby_path>' SCOPE=SPFILE;
-- ALTER SYSTEM SET log_file_name_convert='<pri_path>','<sby_path>' SCOPE=SPFILE;
```

### Step 2 - Build the standby files
Use the **active database duplicate** in `#standby-build` (no pre-existing backup
needed). That runbook is the canonical "create the standby files" procedure; return
here for the broker step.

### Step 3 - Start managed recovery (manual config) OR hand off to the broker
**Manual (no broker):**
```sql
-- AS SYSDBA on the STANDBY, after files are in place and instance is MOUNTED
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;   -- real-time apply
```
**Broker (recommended):** continue to Step 4.

### Step 4 - Enable the Data Guard broker (recommended)
> 19c & 23ai: identical broker syntax. 23ai adds richer `VALIDATE` output and
> per-PDB awareness; the create commands are unchanged.
```sql
-- AS SYSDBA on BOTH primary and standby:
ALTER SYSTEM SET dg_broker_start=TRUE SCOPE=BOTH;
```
```text
# dgmgrl on the PRIMARY host (OS auth). dgmgrl is a HOST tool - not via SQLcl MCP.
dgmgrl /
CREATE CONFIGURATION 'dg_prod' AS PRIMARY DATABASE IS '<PRIMARY>'
  CONNECT IDENTIFIER IS '<TNS_PRIMARY>';
ADD DATABASE '<STANDBY>' AS CONNECT IDENTIFIER IS '<TNS_STANDBY>';
ENABLE CONFIGURATION;
```

### Diagnostics / verification
```text
dgmgrl /
SHOW CONFIGURATION;                 -- expect: SUCCESS, both DBs, no warnings
SHOW DATABASE '<STANDBY>';          -- Intended State: APPLY-ON ; Transport: ON
VALIDATE DATABASE '<STANDBY>';      -- checks SRLs, params, flashback, ready-for-role
SHOW CONFIGURATION LAG;
```
```sql
-- via dba_ai_conn (read-only) on the standby:
@sql/dg_status.sql                  -- MRP0 running, apply lag ~0, no V$ARCHIVE_GAP rows
```
- [ ] `SHOW CONFIGURATION` = **SUCCESS**; `VALIDATE DATABASE` reports **Ready for
      Switchover/Failover: YES**.
- [ ] `KEYVAL mrp_running=YES`, `KEYVAL archive_gaps=0` in `dg_status.sql`.
- [ ] `log_event data-guard dg-setup T3 false ok ...` recorded.

### Rollback / teardown
- Setup is additive and reversible. To back out: `dgmgrl /` -> `DISABLE
  CONFIGURATION;` `REMOVE CONFIGURATION;`, then on the primary
  `ALTER SYSTEM SET log_archive_dest_state_2='DEFER'` and reset
  `log_archive_dest_2`/`log_archive_config`. The standby files can be dropped.
- Nothing on the primary's data is changed by setup; the risky part is the
  parameter changes - they are all `ALTER SYSTEM` reversible.

---

<a id="failover"></a>
## 2. Failover operation - TIER 3

**Anchor:** `#failover` · **task-id:** `dg-failover`

### When it applies
The **primary is lost** (or unrecoverable within RTO) and you must **promote a
standby to primary**. Failover is for an unplanned outage. **A switchover (planned,
zero-data-loss, role swap) is preferred whenever the primary is still reachable** -
if the old primary is alive, do a switchover instead (see the note at the end).
Failover may **lose** the redo that never reached the standby (none lost in Max
Protection/MaxAvailability with zero-lag synchronous transport).

> **DESTRUCTIVE / IRREVERSIBLE without reinstate.** After failover the old primary
> can rejoin **only** via reinstate (`#reinstate`, needs Flashback) or full rebuild
> (`#standby-build`). The configuration gets a new primary; any redo not received is
> permanently lost.

### Pre-flight checklist (plus universal list)
- [ ] **Confirm the primary is actually down / unrecoverable** and will NOT come
      back mid-failover (split-brain risk). If it is recoverable in-window, STOP and
      do a switchover.
- [ ] **Choose the failover target** standby. Check **how much redo it has** -
      `apply lag` and last received sequence (`sql/dg_apply_lag.sql`). Pick the most
      current standby. Quantify expected data loss and get sign-off.
- [ ] **Fence the old primary** (stop its instance / network) to prevent it writing
      after the new primary opens. Two primaries on the same DBID = corruption.
- [ ] Flashback ON on the (to-be) old primary if you want auto-reinstate after.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-failover ...#failover`.

### Assess data loss BEFORE committing (read-only, on the standby)
```sql
-- via dba_ai_conn on the standby
@sql/dg_apply_lag.sql               -- last_received vs last_applied per thread; gaps
SELECT thread#, MAX(sequence#) FROM v$archived_log WHERE applied='YES' GROUP BY thread#;
```

### Execution - BROKER path (recommended; SYSDBA not needed for dgmgrl with OS auth)
> 19c & 23ai: identical `dgmgrl` syntax. 23ai may add per-PDB failover nuances; the
> database-level command below is unchanged.
```text
dgmgrl /
CONNECT /              -- OS auth, on a SURVIVING host that can reach the target standby
SHOW CONFIGURATION;    -- confirm primary is unreachable / down
VALIDATE DATABASE '<STANDBY>';     -- confirm it is a viable failover target
FAILOVER TO '<STANDBY>';           -- complete failover (applies all available redo)
-- (immediate, more data loss): FAILOVER TO '<STANDBY>' IMMEDIATE;
SHOW CONFIGURATION;                -- new primary should show ROLE: PRIMARY
```

### Execution - MANUAL path (no broker; SYSDBA on the standby)
```sql
-- AS SYSDBA on the chosen standby
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;
-- finish applying available redo and terminate the gap:
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE FINISH;          -- best effort, may warn
ALTER DATABASE ACTIVATE STANDBY DATABASE;                        -- convert to primary
-- restart in primary role:
SHUTDOWN IMMEDIATE;
STARTUP;
-- if protection mode was Max Protection and you lost the only sync target, you may
-- need: ALTER DATABASE SET STANDBY DATABASE TO MAXIMIZE PERFORMANCE;  -- then re-raise later
```

### Post-failover (both paths)
```sql
-- new primary, via dba_ai_conn (read-only verify)
SELECT db_unique_name, database_role, open_mode FROM v$database;   -- PRIMARY / READ WRITE
SELECT name, open_mode FROM v$pdbs;                                 -- reopen PDBs as needed
```
- [ ] Repoint applications / services to the new primary (TNS, service relocation,
      `srvclt`/`dbms_service`). Re-enable redo transport to any remaining standbys.
- [ ] **Reinstate or rebuild the old primary** as a standby ASAP (`#reinstate` /
      `#standby-build`) to restore DR protection. Until then you have NO standby.
- [ ] `log_event data-guard dg-failover T3 false ok lost_redo=<seq> ...`.

### Decision branch: switchover instead (primary still alive)
If the primary is reachable, do a **planned switchover** (zero data loss, fully
reversible):
```text
dgmgrl /
VALIDATE DATABASE '<STANDBY>';     -- Ready for Switchover: YES
SWITCHOVER TO '<STANDBY>';         -- broker swaps roles and restarts both DBs
SHOW CONFIGURATION;
```
Manual switchover (no broker, SYSDBA on both): on primary
`ALTER DATABASE COMMIT TO SWITCHOVER TO PHYSICAL STANDBY WITH SESSION SHUTDOWN;`
then on the target standby `ALTER DATABASE COMMIT TO SWITCHOVER TO PRIMARY;` and
restart each in its new role.

### Rollback / abort guidance
- **Before** issuing `FAILOVER`/`ACTIVATE`, nothing is committed - just keep the
  standby applying or start a switchover instead.
- **After** failover there is no in-place undo: the only "rollback" is to reinstate
  the old primary as a standby and (if desired) switch back later. Hence the
  fence-old-primary step is mandatory.
- If `FAILOVER` errors mid-way: do NOT also activate manually. Re-run
  `SHOW CONFIGURATION` / check the broker log (`$ORACLE_BASE/diag/.../drc<sid>.log`)
  and the alert log; resolve transport/apply state before retrying.

---

<a id="reinstate"></a>
## 3. Reinstate failed primary - TIER 3

**Anchor:** `#reinstate` · **task-id:** `dg-reinstate`

### When it applies
After a **failover**, bring the **old primary** back as a **standby** of the new
primary - **without** a full rebuild - by **flashing it back** to before the standby
became primary, then converting it to a physical standby. Requires the old primary
to have **Flashback Database ON** (or a guaranteed restore point) and a still-intact
datafile set. If Flashback was OFF or the old primary's files are gone, you must
**rebuild** instead (`#standby-build`).

### Pre-flight checklist (plus universal list)
- [ ] Failover has **completed** and the **new primary is healthy** and accepting
      connections.
- [ ] Old primary had **Flashback ON** before the failover (check `V$DATABASE.
      FLASHBACK_ON`, `V$FLASHBACK_DATABASE_LOG`), OR a guaranteed restore point taken
      pre-failover exists. If neither -> go to `#standby-build`.
- [ ] The standby-became-primary's **standby_became_primary_scn** is known (the
      broker computes it; manual path queries it below).
- [ ] Network/listener between old and new primary OK; password files match.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-reinstate ...#reinstate`.

### Execution - BROKER path (the easy, recommended path)
> 19c & 23ai: identical. If Flashback is ON, the broker reinstates **automatically**
> in most cases; if not automatic, do it explicitly:
```text
dgmgrl /
CONNECT /          -- to the NEW primary
SHOW CONFIGURATION;                       -- old primary shows: DISABLED / ORA-16661 reinstate
# start the old primary instance to MOUNT first (on its host):
#   sqlplus / as sysdba ->  STARTUP MOUNT;
REINSTATE DATABASE '<OLD_PRIMARY>';       -- broker flashes back + converts to standby
SHOW CONFIGURATION;                       -- both healthy; old primary now PHYSICAL STANDBY
SHOW DATABASE '<OLD_PRIMARY>';            -- Intended State: APPLY-ON
```

### Execution - MANUAL path (no broker; SYSDBA on the OLD primary)
```sql
-- 1) On the NEW primary (via dba_ai_conn, read-only): get the flashback SCN
SELECT standby_became_primary_scn FROM v$database;   -- note this value -> <SBP_SCN>

-- 2) On the OLD primary, AS SYSDBA:
STARTUP MOUNT;                                   -- from a clean shutdown/abort state
FLASHBACK DATABASE TO SCN <SBP_SCN>;             -- rewind past the divergence point
ALTER DATABASE CONVERT TO PHYSICAL STANDBY;      -- becomes a standby of the new primary
SHUTDOWN IMMEDIATE;
STARTUP MOUNT;
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION; -- start real-time apply
```
> On the NEW primary ensure redo transport to `<OLD_PRIMARY>` is configured/enabled
> (`log_archive_dest_n ... SERVICE=<TNS_OLD_PRIMARY> ... DB_UNIQUE_NAME=<OLD_PRIMARY>`,
> `log_archive_dest_state_n=ENABLE`) so the reinstated standby receives redo.

### Diagnostics / verification
```text
dgmgrl /
SHOW CONFIGURATION;                 -- SUCCESS; old primary = PHYSICAL STANDBY, APPLY-ON
VALIDATE DATABASE '<OLD_PRIMARY>';  -- gaps resolved, ready for role again
```
```sql
-- via dba_ai_conn on the reinstated standby:
@sql/dg_status.sql                  -- database_role=PHYSICAL STANDBY, MRP running, lag shrinking
SELECT thread#,low_sequence#,high_sequence# FROM v$archive_gap;   -- should drain to empty
```
- [ ] Apply lag converging toward 0; no persistent archive gaps.
- [ ] (Optional) once caught up, **switch back** to the original primary with a
      planned switchover (`#failover` switchover branch) during a window.
- [ ] `log_event data-guard dg-reinstate T3 false ok ...`.

### Rollback / abort guidance
- If `FLASHBACK DATABASE` cannot reach `<SBP_SCN>` (insufficient flashback logs) or
  `CONVERT TO PHYSICAL STANDBY` fails, **abandon reinstate and rebuild** the standby
  from the new primary (`#standby-build`). The old primary's diverged data is not
  usable as-is.
- The reinstate itself does not touch the **new primary**; if it fails, the new
  primary keeps running unaffected - you simply remain without that standby until
  rebuild.

---

<a id="standby-build"></a>
## 4. Standby database build / rebuild - TIER 3

**Anchor:** `#standby-build` · **task-id:** `dg-standby-build`

### When it applies
Create a brand-new physical standby, or **rebuild** a standby that is too far behind,
corrupt, or was a failed primary that cannot be reinstated. Canonical method is
**RMAN active database duplicate FOR STANDBY** (copies directly from the running
primary over the network - no pre-staged backup needed). Structural and overwriting
on the standby host.

### Pre-flight checklist (plus universal list)
- [ ] Primary prepared per `#dg-setup` Step 1 (FORCE LOGGING, archivelog, params).
- [ ] Standby host has `<ORACLE_HOME>` installed (same version/patch level as
      primary - check `opatch lsinventory` on both), directories created
      (`adump`, datafile/redo paths, FRA), and an **init/spfile + password file**
      copied from primary (so SYS/redo transport password matches).
- [ ] **Static listener** on the standby host for the standby instance (so RMAN can
      `STARTUP NOMOUNT` it over the net) and `<TNS_STANDBY>` resolves both ways.
- [ ] If TDE is in use, the **keystore/wallet is copied** to the standby
      (`V$ENCRYPTION_WALLET` OPEN on primary; standby needs the same keys or
      duplicate will fail on encrypted tablespaces).
- [ ] Enough space on the standby for a full copy of the primary.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-standby-build ...#standby-build`.

### Step 1 - Start the standby instance NOMOUNT (SYSDBA on standby)
```sql
-- AS SYSDBA on the standby host, using the copied pfile/spfile + password file
STARTUP NOMOUNT;
```

### Step 2 - RMAN active duplicate FOR STANDBY (run from the PRIMARY host)
> 19c & 23ai: same `DUPLICATE ... FOR STANDBY FROM ACTIVE DATABASE` syntax. 23ai
> defaults to `USING BACKUPSET` transport for active duplicate (more efficient over
> the wire); both versions accept the form below. Record observed behaviour in
> `version-notes.md`.
```text
# rman on the primary host; OS/wallet auth only - NEVER sys/password@db on argv.
rman target sys@<TNS_PRIMARY> auxiliary sys@<TNS_STANDBY>
# (the SYS password resolves from the wallet/password file via the alias; if
#  prompted, the operator types it interactively - it is never on the command line)

RUN {
  ALLOCATE CHANNEL pri1 TYPE DISK;
  ALLOCATE AUXILIARY CHANNEL sby1 TYPE DISK;
  DUPLICATE TARGET DATABASE FOR STANDBY
    FROM ACTIVE DATABASE
    DORECOVER
    SPFILE
      SET db_unique_name='<STANDBY>'
      SET fal_server='<TNS_PRIMARY>'
      SET log_archive_config='DG_CONFIG=(<PRIMARY>,<STANDBY>)'
      SET log_archive_dest_2='SERVICE=<TNS_PRIMARY> ASYNC VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=<PRIMARY>'
      SET standby_file_management='AUTO'
      -- if paths differ:
      -- SET db_file_name_convert='<pri>','<sby>'
      -- SET log_file_name_convert='<pri>','<sby>'
    NOFILENAMECHECK;
}
```

### Step 3 - Add SRLs + start apply (SYSDBA on standby)
```sql
-- standby comes up MOUNTED after duplicate; add standby redo logs if not copied:
ALTER DATABASE ADD STANDBY LOGFILE THREAD 1 SIZE 1024M;   -- repeat per group/thread
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;
```

### Step 4 - (Re)add to the broker if used
```text
dgmgrl /
ADD DATABASE '<STANDBY>' AS CONNECT IDENTIFIER IS '<TNS_STANDBY>';   -- new build
# rebuild of an existing broker member that was removed:
#   first REMOVE DATABASE '<STANDBY>'; then ADD DATABASE ... ; ENABLE DATABASE '<STANDBY>';
ENABLE CONFIGURATION;
```

### Decision branch: REBUILD of an existing standby
1. Stop apply on the old standby: `ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;`
2. If under broker: `dgmgrl / -> REMOVE DATABASE '<STANDBY>';`
3. `SHUTDOWN IMMEDIATE;` then proceed from **Step 1** (NOMOUNT) - the duplicate
   overwrites the old files (`NOFILENAMECHECK`). Ensure old datafiles are removed
   or the same paths are reused intentionally.

### Diagnostics / verification
```text
dgmgrl /
SHOW CONFIGURATION; VALIDATE DATABASE '<STANDBY>';
```
```sql
@sql/dg_status.sql                  -- role=PHYSICAL STANDBY, MRP0 running, gaps draining
SELECT * FROM v$archive_gap;        -- should be empty once caught up
SELECT process,status FROM v$managed_standby WHERE process='MRP0';
```
- [ ] Apply lag converging to 0; `VALIDATE DATABASE` = Ready for role.
- [ ] `log_event data-guard dg-standby-build T3 false ok ...`.

### Rollback / abort guidance
- A **new build** is non-destructive to the primary; if it fails, drop the partial
  standby files and retry. The primary is untouched (active duplicate only reads).
- A **rebuild** overwrites the target standby's files - that is intended (the old
  copy was unusable). It does NOT touch the primary. If the duplicate aborts midway,
  the standby is incomplete: clean its files and re-run from Step 1.
- Watch for: missing password file (RMAN auxiliary connect fails), TDE keys absent
  (encrypted-tablespace restore errors), `NOFILENAMECHECK` omitted when reusing
  paths (RMAN refuses to overwrite).

---

<a id="active-dg"></a>
## 5. Active Data Guard setup - TIER 3 (architecture) / T2 toggle exists

**Anchor:** `#active-dg` · **task-id:** `dg-active-setup`

### When it applies
Architect **real-time query** (read-only workload on the standby while apply
continues) and related ADG features (Far Sync, real-time cascade, automatic block
media recovery, DML redirection in 19c+/23ai). **Active Data Guard is a separately
licensed EE option** - the design/enablement decision is a T3 gate.

> **Note on automation:** the *reversible open-mode toggle* (open standby READ ONLY
> WITH APPLY, or revert to MOUNTED) is implemented as a **T2** script -
> `scripts/active_data_guard.sh|ps1` (enable/disable, `--dry-run` default,
> `--execute` to act, idempotent). That script handles the in-DB statement safely.
> THIS runbook covers the broader architecture, licensing, and the features that are
> genuinely T3 (Far Sync, cascade, DML redirect).

### Pre-flight checklist (plus universal list)
- [ ] **Licensing confirmed**: Active Data Guard option is licensed for this site.
      (Opening a standby read-only *without* apply is allowed without ADG; read-only
      *with* apply = ADG = licensed.)
- [ ] A healthy physical standby exists and is caught up (`sql/dg_apply_lag.sql`).
- [ ] Read workload routing planned (separate service on the standby, or role-based
      services that follow the standby role).
- [ ] Approval token. Gate: `require_approval_token data-guard dg-active-setup ...#active-dg`.

### Enable real-time query (the part the T2 script automates)
> 19c & 23ai: identical. Operators may simply run the **T2 script** instead:
> `scripts/active_data_guard.sh enable --execute`.
```sql
-- AS SYSDBA (or dba_ai_conn with privilege) on the physical standby:
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;
ALTER DATABASE OPEN READ ONLY;
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;     -- apply continues while open
-- verify:
SELECT open_mode FROM v$database;                    -- READ ONLY WITH APPLY
```

### Role-based read service (so reporting follows the standby)
```sql
-- create a service that is only started in the PHYSICAL STANDBY role
BEGIN
  DBMS_SERVICE.CREATE_SERVICE(service_name => 'rpt_ro', network_name => 'rpt_ro');
END;
/
-- start it only when this DB is a standby (use a role-change trigger or broker
-- service management); document the trigger in your site standard.
```

### Far Sync (zero-data-loss over distance) - T3, broker
> 19c & 23ai: identical. Far Sync is a lightweight instance (control file + SRLs +
> archive logs, no datafiles) that receives sync redo near the primary and forwards
> async to a remote standby.
```text
# build a Far Sync instance (NOMOUNT, control file created FOR FAR SYNC), then:
dgmgrl /
ADD FAR_SYNC '<FARSYNC>' AS CONNECT IDENTIFIER IS '<TNS_FARSYNC>';
EDIT FAR_SYNC '<FARSYNC>' SET PROPERTY RedoRoutes='(<PRIMARY> : <FARSYNC> SYNC)';
EDIT DATABASE '<STANDBY>' SET PROPERTY RedoRoutes='(<FARSYNC> : <STANDBY> ASYNC)';
ENABLE CONFIGURATION;
```

### DML redirection (run DML on the ADG standby; it is transparently sent to primary)
> **Version delta:** introduced in **19c** (`ADG_REDIRECT_DML` session/system),
> broadened in **23ai** (more automatic, broader statement support). Enable per
> session: `ALTER SESSION ENABLE ADG_REDIRECT_DML;` Document the exact level in
> `version-notes.md`.

### Diagnostics / verification
```sql
SELECT database_role, open_mode FROM v$database;     -- PHYSICAL STANDBY / READ ONLY WITH APPLY
SELECT process,status FROM v$managed_standby WHERE process='MRP0';   -- APPLYING_LOG
@sql/dg_status.sql
```
- [ ] Read sessions land on the standby service; apply continues (MRP0 running).
- [ ] `log_event data-guard dg-active-setup T3 false ok ...`.

### Rollback
- Fully reversible: `scripts/active_data_guard.sh disable --execute` (or the manual
  `CANCEL; ALTER DATABASE CLOSE; RECOVER MANAGED STANDBY DATABASE DISCONNECT;`)
  returns to classic MOUNTED standby. Removing Far Sync: `dgmgrl /` ->
  `REMOVE FAR_SYNC '<FARSYNC>';` and reset RedoRoutes.

---

<a id="fsfo"></a>
## 6. Fast-Start Failover (FSFO) configuration - TIER 3

**Anchor:** `#fsfo` · **task-id:** `dg-fsfo`

### When it applies
Configure **automatic failover**: the broker + an independent **observer** fail over
to the standby automatically when the primary is lost beyond a threshold, and
auto-reinstate the old primary when it returns. FSFO **requires the broker** and a
target standby in **MaxAvailability** (SYNC, recommended) or **MaxPerformance**
(ASYNC, with a non-zero `FastStartFailoverLagLimit`).

> This both **enables automatic role change** and changes protection mode -
> firmly T3.

### Pre-flight checklist (plus universal list)
- [ ] Broker configured and **SUCCESS** (`#dg-setup`).
- [ ] **Flashback Database ON** on BOTH primary and standby (required for
      auto-reinstate of the old primary).
- [ ] Protection: **MaxAvailability + SYNC** transport on the FSFO target (zero data
      loss), OR MaxPerformance + ASYNC with an accepted `FastStartFailoverLagLimit`.
- [ ] A **dedicated observer host** (`<DG_OBSERVER_HOST>`) - NOT on the primary or
      standby - with Oracle client + `dgmgrl` and TNS to both DBs. Plan a **second
      observer** (19c+ supports multiple observers; one is master) for resilience.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-fsfo ...#fsfo`.

### Step 1 - Set protection mode + properties (broker)
> 19c & 23ai: identical broker properties. 23ai supports multiple registered
> observers more cleanly and per-PDB nuances; commands below are unchanged.
```text
dgmgrl /
# zero-data-loss target: synchronous transport + MaxAvailability
EDIT DATABASE '<PRIMARY>' SET PROPERTY LogXptMode='SYNC';
EDIT DATABASE '<STANDBY>' SET PROPERTY LogXptMode='SYNC';
EDIT CONFIGURATION SET PROTECTION MODE AS MaxAvailability;

# designate the FSFO target and thresholds
EDIT CONFIGURATION SET PROPERTY FastStartFailoverTarget='<STANDBY>';
EDIT CONFIGURATION SET PROPERTY FastStartFailoverThreshold='30';     -- seconds primary unreachable
# for ASYNC/MaxPerformance only, bound the data loss:
# EDIT CONFIGURATION SET PROPERTY FastStartFailoverLagLimit='30';    -- seconds of redo
```

### Step 2 - Enable FSFO and start the observer
```text
dgmgrl /
ENABLE FAST_START FAILOVER;          -- (ASYNC: ENABLE FAST_START FAILOVER LAG ...)
SHOW FAST_START FAILOVER;            -- shows target, threshold, observer state (no observer yet)
```
```text
# On the OBSERVER host (<DG_OBSERVER_HOST>), a long-running process - run it under a
# service/daemon so it survives logout:
dgmgrl /
START OBSERVER;                      -- 19c & 23ai
# 19c+ named/multiple observers:
#   START OBSERVER '<obs_name>' IN BACKGROUND FILE IS '/path/fsfo.dat';
```

### Diagnostics / verification
```text
dgmgrl /
SHOW CONFIGURATION;                  -- "Fast-Start Failover: ENABLED" ; status SUCCESS
SHOW FAST_START FAILOVER;            -- Observer present + CONNECTED; threshold; target
SHOW DATABASE '<PRIMARY>';           -- Fast-Start Failover Status: SYNCHRONIZED
VALIDATE DATABASE '<STANDBY>';       -- Ready for failover
```
```sql
-- via dba_ai_conn (read-only):
SELECT fs_failover_status, fs_failover_mode, fs_failover_observer_present
  FROM v$database;                   -- SYNCHRONIZED / observer present
```
- [ ] Status **SYNCHRONIZED** (SYNC) or **TARGET UNDER LAG LIMIT** (ASYNC).
- [ ] Observer **CONNECTED**; test with a controlled outage in a maintenance window
      if policy allows.
- [ ] `log_event data-guard dg-fsfo T3 false ok ...`.

### Rollback / disable
```text
dgmgrl /
DISABLE FAST_START FAILOVER;         -- stops automatic failover
STOP OBSERVER;                       -- on the observer host (or 'STOP OBSERVER ALL')
# optionally revert protection mode:
EDIT CONFIGURATION SET PROTECTION MODE AS MaxPerformance;
EDIT DATABASE '<PRIMARY>' SET PROPERTY LogXptMode='ASYNC';
```
- Disabling FSFO is non-destructive and reversible. **Caution:** while FSFO is
  ENABLED, manual maintenance that bounces the primary can trip an automatic
  failover - **DISABLE FSFO (or place the broker in maintenance) before planned
  primary outages.**

---

<a id="snapshot-standby"></a>
## 7. Snapshot standby conversion - TIER 3

**Anchor:** `#snapshot-standby` · **task-id:** `dg-snapshot-standby`

### When it applies
Temporarily convert a **physical standby** into a **snapshot standby** - a fully
**open read-write** clone (e.g. for testing against production-like data) that still
**receives** redo but does **not apply** it. When done, convert it **back** to a
physical standby; the broker/Oracle **discards all the read-write changes** (via an
implicit guaranteed restore point) and **catches up** apply. The discard-on-convert-
back is why this is destructive to the snapshot's interim data.

### Pre-flight checklist (plus universal list)
- [ ] The DB is a healthy **physical standby**, caught up (`sql/dg_apply_lag.sql`).
- [ ] **Flashback Database** capability available + enough FRA for the **guaranteed
      restore point** Oracle creates automatically (all redo received while it is a
      snapshot must be retained until convert-back, so FRA can grow - size it).
- [ ] Everyone understands the standby provides **NO failover protection** while it
      is a snapshot (redo is received but not applied; convert-back + catch-up takes
      time). If this is your only standby, accept the DR gap or do not proceed.
- [ ] All interim read-write changes on the snapshot **will be permanently
      discarded** on convert-back. Export anything you need to keep first.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-snapshot-standby ...#snapshot-standby`.

### Convert TO snapshot standby
> 19c & 23ai: identical. Broker path recommended when broker is in use.
**Broker path:**
```text
dgmgrl /
CONVERT DATABASE '<STANDBY>' TO SNAPSHOT STANDBY;
SHOW DATABASE '<STANDBY>';           -- Role: SNAPSHOT STANDBY ; open read write
```
**Manual path (SYSDBA on the standby):**
```sql
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;   -- stop apply
-- (Oracle creates a guaranteed restore point automatically during the convert)
ALTER DATABASE CONVERT TO SNAPSHOT STANDBY;               -- needs MOUNT; bounce if open
SHUTDOWN IMMEDIATE;
STARTUP;                                                  -- opens READ WRITE
SELECT database_role, open_mode FROM v$database;          -- SNAPSHOT STANDBY / READ WRITE
```

### Use it, then convert BACK to physical standby (discards changes)
> The convert-back **flashes back** to the auto restore point and resumes apply.
**Broker path:**
```text
dgmgrl /
CONVERT DATABASE '<STANDBY>' TO PHYSICAL STANDBY;   -- discards RW changes, resumes apply
SHOW DATABASE '<STANDBY>';                          -- Role: PHYSICAL STANDBY ; APPLY-ON
```
**Manual path (SYSDBA on the standby):**
```sql
STARTUP MOUNT FORCE;                                -- if open, bring to MOUNT
ALTER DATABASE CONVERT TO PHYSICAL STANDBY;
SHUTDOWN IMMEDIATE;
STARTUP MOUNT;
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;    -- catch up on retained redo
```

### Diagnostics / verification
```sql
-- as snapshot: SNAPSHOT STANDBY / READ WRITE
SELECT database_role, open_mode FROM v$database;
SELECT name, guarantee_flashback_database FROM v$restore_point;   -- auto GRP present
-- after convert-back: PHYSICAL STANDBY, MRP running, lag draining
@sql/dg_status.sql
SELECT * FROM v$archive_gap;
```
- [ ] After convert-back: role = PHYSICAL STANDBY, MRP0 running, apply lag draining
      to 0, auto restore point gone.
- [ ] `log_event data-guard dg-snapshot-standby T3 false ok phase=<to-snapshot|to-physical> ...`.

### Rollback / abort guidance
- The conversion is itself the reversible mechanism (snapshot <-> physical). If
  convert-back fails, the auto guaranteed restore point still exists - you can retry
  the convert, or manually `FLASHBACK DATABASE TO RESTORE POINT <auto_grp>;` then
  `CONVERT TO PHYSICAL STANDBY`.
- **Do not drop the auto restore point** while in snapshot mode - that breaks
  convert-back and forces a full rebuild.
- If FRA fills while in snapshot mode (received redo + flashback logs pile up),
  apply is already stopped; add FRA space and convert back promptly to drain.

---

<a id="cascaded-standby"></a>
## 8. Cascaded standby setup - TIER 3

**Anchor:** `#cascaded-standby` · **task-id:** `dg-cascaded-standby`

### When it applies
Set up a **standby-of-a-standby**: the primary ships redo to a first standby (the
**cascading standby**), which **forwards** that redo to one or more downstream
**cascaded standbys** - offloading redo-transport work from the primary (useful for
many remote standbys or thin WAN links). Cascaded standbys can also be **real-time
cascade** (forward redo as it arrives, not just on log switch).

> Structural multi-tier topology change. Cascading standbys must be **physical**;
> the cascading standby forwards redo only while in the **physical standby** role.

### Pre-flight checklist (plus universal list)
- [ ] Tier-1 standby (`<STANDBY1>`) exists, healthy, caught up.
- [ ] Tier-2 standby host prepared exactly like a normal standby build
      (`#standby-build` prereqs: home, dirs, password file, listener, TDE keys).
- [ ] `db_unique_name` chosen for `<STANDBY2>`; all three names in
      `log_archive_config DG_CONFIG`.
- [ ] **Real-time cascade** decision (requires SRLs on the cascading standby and is
      an EE feature). Plan SRLs on `<STANDBY1>` accordingly.
- [ ] Approval token. Gate: `require_approval_token data-guard dg-cascaded-standby ...#cascaded-standby`.

### Step 1 - Widen the DG config to include all three (SYSDBA on primary)
```sql
ALTER SYSTEM SET log_archive_config='DG_CONFIG=(<PRIMARY>,<STANDBY1>,<STANDBY2>)' SCOPE=BOTH;
```

### Step 2 - Build the tier-2 standby FROM the cascading standby
Build `<STANDBY2>` using `#standby-build` (RMAN active duplicate), but **source from
`<STANDBY1>`** (the cascading standby) rather than the primary, so the primary is not
loaded:
```text
# rman on the <STANDBY1> host; OS/wallet auth
rman target sys@<TNS_STANDBY1> auxiliary sys@<TNS_STANDBY2>
RUN {
  ALLOCATE CHANNEL c1 TYPE DISK;
  ALLOCATE AUXILIARY CHANNEL a1 TYPE DISK;
  DUPLICATE TARGET DATABASE FOR STANDBY FROM ACTIVE DATABASE DORECOVER SPFILE
    SET db_unique_name='<STANDBY2>'
    SET log_archive_config='DG_CONFIG=(<PRIMARY>,<STANDBY1>,<STANDBY2>)'
    SET fal_server='<TNS_STANDBY1>','<TNS_PRIMARY>'
    NOFILENAMECHECK;
}
```

### Step 3 - Configure the CASCADING standby to forward redo (SYSDBA on `<STANDBY1>`)
> 19c & 23ai: identical. `VALID_FOR=(STANDBY_LOGFILES,STANDBY_ROLE)` is the key that
> makes the dest forward *received* redo while in the standby role. Add
> `... ` real-time cascade by ensuring `<STANDBY1>` has SRLs and the forward dest is
> active.
```sql
-- on <STANDBY1>: forward to <STANDBY2>
ALTER SYSTEM SET log_archive_dest_3=
  'SERVICE=<TNS_STANDBY2> ASYNC NOAFFIRM
   VALID_FOR=(STANDBY_LOGFILES,STANDBY_ROLE)
   DB_UNIQUE_NAME=<STANDBY2>' SCOPE=BOTH;
ALTER SYSTEM SET log_archive_dest_state_3='ENABLE' SCOPE=BOTH;
```

### Step 4 - Start apply on the tier-2 standby (SYSDBA on `<STANDBY2>`)
```sql
ALTER DATABASE ADD STANDBY LOGFILE THREAD 1 SIZE 1024M;   -- per group/thread if not copied
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;
ALTER SYSTEM SET fal_server='<TNS_STANDBY1>','<TNS_PRIMARY>' SCOPE=BOTH;  -- gap fetch chain
```

### Broker note
The broker (19c & 23ai) models cascade via the **`RedoRoutes`** property rather than
hand-edited `log_archive_dest_n`. If the broker is in use, prefer:
```text
dgmgrl /
ADD DATABASE '<STANDBY2>' AS CONNECT IDENTIFIER IS '<TNS_STANDBY2>';
EDIT DATABASE '<PRIMARY>'  SET PROPERTY RedoRoutes='(LOCAL : <STANDBY1>)';
EDIT DATABASE '<STANDBY1>' SET PROPERTY RedoRoutes='(<PRIMARY> : <STANDBY2>)';   -- cascade
ENABLE CONFIGURATION;
```
> Let the broker own the routes; do **not** also hand-edit `log_archive_dest_n` for
> members the broker manages (it will overwrite/conflict).

### Diagnostics / verification
```sql
-- on <STANDBY1> (the cascading standby): the forward dest should be VALID
SELECT dest_id, dest_name, status, target, recovery_mode, error
  FROM v$archive_dest_status WHERE dest_id=3;
-- on <STANDBY2> (cascaded): receiving + applying
@sql/dg_status.sql
SELECT process, status FROM v$managed_standby;   -- RFS receiving, MRP0 applying
SELECT * FROM v$archive_gap;                      -- empty once caught up
```
```text
dgmgrl /
SHOW CONFIGURATION;          -- all three members; cascade shown under RedoRoutes
VALIDATE DATABASE '<STANDBY2>';
```
- [ ] `<STANDBY2>` receives redo via `<STANDBY1>` (not directly from primary) and
      applies it; apply lag drains.
- [ ] `log_event data-guard dg-cascaded-standby T3 false ok ...`.

### Rollback / teardown
- Reversible: on `<STANDBY1>` `ALTER SYSTEM SET log_archive_dest_state_3='DEFER'`
  and clear `log_archive_dest_3` (or remove the cascade `RedoRoutes`); on the
  primary narrow `DG_CONFIG` back. Drop `<STANDBY2>` files.
- **Caveat:** redo only cascades while `<STANDBY1>` is a **standby**. After a
  switchover/failover that makes `<STANDBY1>` the primary, the cascade topology must
  be re-evaluated (the old primary may need to feed `<STANDBY2>` directly). Document
  the post-role-change routing in your DR plan.

---

## Appendix - cross-cutting diagnostics quick reference

Run these (read-only) any time to characterise Data Guard state before/after a T3 op:

```bash
scripts/dg_status.sh all          # in-DB report + dgmgrl SHOW CONFIGURATION
```
```sql
@sql/dg_status.sql                 # role, mode, lag, MRP, gaps, SRLs (KEYVAL summary)
@sql/dg_apply_lag.sql              # tight lag + last received/applied per thread
@sql/dg_config_check.sql           # PASS/FAIL readiness inventory (params, SRLs, TDE)
```

Key views/tools used above:
- `V$DATABASE` (database_role, open_mode, protection_mode/level, switchover_status,
  dataguard_broker, flashback_on, standby_became_primary_scn, fs_failover_*).
- `V$DATAGUARD_STATS` (apply lag, transport lag), `V$ARCHIVE_GAP`,
  `V$MANAGED_STANDBY` (MRP0/RFS/LNS), `V$ARCHIVE_DEST_STATUS`, `V$STANDBY_LOG`,
  `V$RESTORE_POINT`, `V$DATAGUARD_PROCESS` (23ai), `V$DATAGUARD_CONFIG`.
- `dgmgrl`: `SHOW CONFIGURATION [LAG]`, `SHOW DATABASE`, `VALIDATE DATABASE`,
  `SHOW FAST_START FAILOVER`, broker log `drc<sid>.log` under
  `$ORACLE_BASE/diag/rdbms/<dbun>/<sid>/trace/`.
- Always cross-check the **alert log** during any role change.
