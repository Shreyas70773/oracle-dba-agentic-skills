# Oracle DBA - Capacity Planning & Reporting: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (STRUCTURAL / RESOURCE-PROVISIONING / DDL / DESIGN).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these. By design. The T1
>   reports RECOMMEND; the T2 capture only appends measurement rows. Acting on a
>   recommendation (provisioning) and creating the repo tables (DDL) are human-only.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human reads the runbook, completes the pre-flight
>   checklist, obtains an approval token, then runs the exact commands by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not run DDL, do not provision.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Reporting + the metrics/chargeback
  DDL below run as the **`dba_ai_conn` schema** (a regular DBA-grade account), NOT
  SYS/SYSTEM. The only steps that need `AS SYSDBA` are some host/provisioning steps
  in `#capacity-provision` (e.g. `ALTER SYSTEM ... SCOPE=SPFILE` for static params,
  or instance restart); when SYSDBA is required it is stated inline and supplied
  **interactively** by the operator — never the default, never auto-executed.
- **RMAN / host tools** (srvctl, sqlplus `/ as sysdba`) connect with **OS / wallet
  authentication only**. **NEVER** put `sys/password@db` on a command line.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<TBS_NAME>`, `<CDB_NAME>` are
  values you substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each
  significant event with `log_event capacity <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/capacity/capacity.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/capacity/capacity.log`
- **Approval gate (every section)**. Before any structural step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token capacity <task-id> \
    ".claude/skills/oracle-dba/capacity-planning-reporting/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill capacity -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/capacity-planning-reporting/references/runbooks.md#<anchor>" `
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
       Maintenance window confirmed with stakeholders if a restart/static param is involved.
2. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB` /
       PDB name / host. Provisioning the wrong DB or filesystem is the classic catastrophe.
       `SELECT name, db_unique_name, database_role, cdb FROM v$database;`
3. [ ] **Current state captured for rollback**: note the current values you are about
       to change (`SHOW PARAMETER`, current datafile sizes, current
       `db_recovery_file_dest_size`, current `CON_ID`/PDB). Screenshot or spool them.
4. [ ] **Free space confirmed** at the OS / ASM / filesystem layer for any datafile add
       or FRA grow — the DB-level command will fail (or worse, fill a mount) without it.
       `df -h <mount>` (Linux) / `Get-PSDrive` or `Get-Volume` (Windows); ASM:
       `SELECT name, total_mb, free_mb FROM v$asm_diskgroup;`
5. [ ] **Data Guard awareness**: on Data Guard, datafile adds and `db_files`/online
       structural changes **propagate to the standby via redo** — confirm
       `STANDBY_FILE_MANAGEMENT=AUTO` and that the standby has matching space, or the
       standby will stall (MRP error ORA-01186/ORA-01157). Static parameter changes
       (e.g. `processes`) must be applied on **both** primary and standby.
6. [ ] **RAC awareness**: on RAC apply instance-wide (`SID='*'`) unless intentionally
       per-instance; restarts for static params are **rolling** (one instance at a time).
7. [ ] **Licensing**: AWR / `DBA_HIST_*` need the Diagnostics Pack; Advanced Compression
       and partitioning options are separately licensed. Do not enable a paid feature to
       "fix" capacity without confirming entitlement.

---

## #metrics-repo — Create the space-metrics repository (CPR_SPACE_SNAPSHOT)

**Why T3**: this is **DDL** (CREATE TABLE / SEQUENCE / INDEX) — structural change in
the `dba_ai_conn` schema. The T2 capture (`scripts/capture_space_snapshot.*`)
deliberately **refuses to create it** and no-ops with a NOTE if it is missing; a
human creates it once, here, so capture can then run daily and feed long-term
forecasting (instead of short-window AWR).

**Pre-flight**: universal checklist; decide the owning schema (the `dba_ai_conn`
user) and a tablespace with a little headroom (the table is tiny: one row per
tablespace per day). Approval token recorded.

**Decision branch — do you even need this?**
- You have the **Diagnostics Pack** and only need ~8-31 days of trend ->
  `space_trend_report.sql` / `growth_forecast.sql` already fall back to
  `DBA_HIST_TBSPC_SPACE_USAGE`. You can skip this repo.
- You need **long retention** (quarters/years), are **unlicensed for AWR**, or want
  forecasting independent of AWR snapshot retention -> create the repo.

**Commands (identical on 19c and 23ai EE)** — run via `dba_ai_conn`:

```sql
-- 1) Sequence for surrogate snapshot ids.
CREATE SEQUENCE cpr_space_snapshot_seq START WITH 1 INCREMENT BY 1 NOCACHE NOCYCLE;

-- 2) The snapshot table. One row per (snap_day, tablespace_name).
CREATE TABLE cpr_space_snapshot (
  snap_id          NUMBER        NOT NULL,
  snap_day         DATE          NOT NULL,   -- TRUNC(SYSDATE) — the calendar day key
  snap_time        DATE          NOT NULL,   -- exact capture time
  tablespace_name  VARCHAR2(128) NOT NULL,
  alloc_gb         NUMBER,                   -- sum of datafile bytes
  used_gb          NUMBER,                   -- sum of segment bytes
  max_gb           NUMBER,                   -- autoextend ceiling (GREATEST(bytes,maxbytes))
  CONSTRAINT cpr_space_snapshot_pk PRIMARY KEY (snap_id),
  CONSTRAINT cpr_space_snapshot_uq UNIQUE (snap_day, tablespace_name)
);

-- 3) Helps the trend/forecast range scans by tablespace + day.
CREATE INDEX cpr_space_snapshot_ix1 ON cpr_space_snapshot (tablespace_name, snap_day);

-- 4) (optional) keep the table from bloating: a simple retention purge you can
--    schedule via DBMS_SCHEDULER. Adjust 730 days to your policy.
--    BEGIN
--      DELETE FROM cpr_space_snapshot WHERE snap_day < TRUNC(SYSDATE) - 730;
--      COMMIT;
--    END;
--    /
```

> **23ai note**: you MAY declare the day key as `snap_day DATE` exactly as above on
> both releases. 23ai also supports wider numeric/`VECTOR`/`JSON` types but none are
> needed here — keep the DDL release-neutral so a 19c standby/clone is compatible.
> Do NOT use a 23ai-only datatype in this table if any 19c consumer reads it.

**Verify**:
```sql
SELECT table_name FROM user_tables WHERE table_name = 'CPR_SPACE_SNAPSHOT';
SELECT constraint_name, constraint_type FROM user_constraints
 WHERE table_name = 'CPR_SPACE_SNAPSHOT';   -- expect P (PK) + U (unique)
```
Then run the capture once for real and confirm rows land:
```bash
scripts/capture_space_snapshot.sh --execute
```

**Rollback**: `DROP TABLE cpr_space_snapshot PURGE; DROP SEQUENCE cpr_space_snapshot_seq;`
(Dropping loses captured history — export first if you want to keep it. The capture
will simply revert to its no-op-if-absent behaviour.)

---

## #chargeback-repo — Persist the chargeback rate card & monthly history

**Why T3**: DDL (CREATE TABLE) plus seeding billing-sensitive rate data. The
`chargeback_report.sql` falls back to inline DEFINE rates when these tables are
absent, so this is only needed when you want a **versioned, auditable** rate card
and a **persisted monthly cost history** for finance.

**Pre-flight**: universal checklist; agree the rate card with finance; decide the
billing dimension (PDB vs SCHEMA); approval token recorded.

**Commands (identical on 19c and 23ai EE)** — run via `dba_ai_conn`:

```sql
-- Versioned rate card. The "effective" row is the one with effective_to IS NULL.
CREATE TABLE cpr_rate_card (
  rate_id           NUMBER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  rate_storage_gb   NUMBER NOT NULL,        -- $ per GB-month of allocated storage
  rate_compute_aas  NUMBER NOT NULL,        -- $ per average-active-session-month
  currency          VARCHAR2(8) DEFAULT 'USD' NOT NULL,
  effective_from    DATE DEFAULT SYSDATE NOT NULL,
  effective_to      DATE,                   -- NULL = currently effective
  note              VARCHAR2(256)
);

-- Monthly chargeback history (one row per tenant per period).
CREATE TABLE cpr_chargeback_snapshot (
  period_label      VARCHAR2(16) NOT NULL,  -- e.g. '2026-05'
  tenant_dim        VARCHAR2(16) NOT NULL,  -- 'PDB' | 'SCHEMA'
  tenant_name       VARCHAR2(128) NOT NULL,
  storage_gb        NUMBER,
  aas               NUMBER,
  storage_cost      NUMBER,
  compute_cost      NUMBER,
  total_cost        NUMBER,
  captured_at       DATE DEFAULT SYSDATE NOT NULL,
  CONSTRAINT cpr_chargeback_pk PRIMARY KEY (period_label, tenant_dim, tenant_name)
);

-- Seed the first effective rate (substitute the finance-agreed numbers).
INSERT INTO cpr_rate_card (rate_storage_gb, rate_compute_aas, note)
VALUES (0.12, 45.00, 'initial rate card per FY26 finance agreement');
COMMIT;
```

> **Rate change procedure (audit-safe)**: never UPDATE an effective row's rate.
> Close the current one and insert a new one:
> ```sql
> UPDATE cpr_rate_card SET effective_to = SYSDATE WHERE effective_to IS NULL;
> INSERT INTO cpr_rate_card (rate_storage_gb, rate_compute_aas, note)
>   VALUES (0.14, 48.00, 'FY27 revision'); COMMIT;
> ```
> `chargeback_report.sql` reads the row `WHERE effective_to IS NULL`.

> **23ai note**: `GENERATED BY DEFAULT AS IDENTITY` is supported on 19c and 23ai.
> If you must run on 12.1 or earlier (out of scope here) use a sequence instead.

**Verify**: `SELECT * FROM cpr_rate_card WHERE effective_to IS NULL;` returns one row;
re-run `run_report.sh --report chargeback` and confirm the header now reads
`rate card source: CPR_RATE_CARD (effective)`.

**Rollback**: `DROP TABLE cpr_chargeback_snapshot PURGE; DROP TABLE cpr_rate_card PURGE;`
(report reverts to inline DEFINE rates).

---

## #capacity-provision — Act on a capacity recommendation (PROVISIONING)

**Why T3**: this is where a recommendation becomes a **structural / resource
change** — adding storage, growing the FRA, raising session limits, or scaling
compute. None of it is auto-executed; `capacity_recommendation.sql` only points
here. **Not trivially reversible** (you can usually shrink/lower again, but a
filled mount or a wrongly-sized SGA can cause an outage). Approval token mandatory.

**Pre-flight (in addition to the universal checklist)**:
- [ ] Re-run the read-only reports so you act on current data:
      `run_report.sh --report recommendation` and `--report forecast`.
- [ ] Identify the **exact bottleneck** the recommendation flagged (SPACE / SESSIONS
      / FRA / MEMORY) and the object. Do not provision blindly.
- [ ] Confirm **OS/ASM free space** (checklist item 4) before any datafile/FRA grow.
- [ ] On Data Guard confirm `STANDBY_FILE_MANAGEMENT=AUTO` and standby headroom.

### Diagnostics first (read-only — safe to run any time, via `dba_ai_conn`)

```sql
-- Tablespace headroom vs autoextend ceiling (the report's SPACE signal).
SELECT df.tablespace_name,
       ROUND(NVL(us.used,0)/1073741824,2)                   AS used_gb,
       ROUND(df.maxb/1073741824,2)                          AS ceiling_gb,
       ROUND(NVL(us.used,0)/NULLIF(df.maxb,0)*100,1)         AS used_pct_max
FROM  (SELECT tablespace_name, SUM(bytes) allocb,
              SUM(CASE WHEN autoextensible='YES' THEN GREATEST(bytes,maxbytes) ELSE bytes END) maxb
       FROM dba_data_files GROUP BY tablespace_name) df
LEFT JOIN (SELECT tablespace_name, SUM(bytes) used FROM dba_segments GROUP BY tablespace_name) us
       ON us.tablespace_name = df.tablespace_name
ORDER BY used_pct_max DESC NULLS LAST;

-- FRA pressure.
SELECT file_type, percent_space_used, percent_space_reclaimable
FROM   v$recovery_area_usage ORDER BY percent_space_used DESC;
SELECT name, space_limit/1073741824 limit_gb, space_used/1073741824 used_gb
FROM   v$recovery_file_dest;

-- Sessions / processes headroom.
SELECT resource_name, current_utilization, max_utilization, limit_value
FROM   v$resource_limit
WHERE  resource_name IN ('processes','sessions','transactions');

-- Memory advisors (do we even benefit from more SGA/PGA?).
SELECT sga_size, sga_size_factor, estd_db_time_factor FROM v$sga_target_advice ORDER BY sga_size_factor;
SELECT pga_target_for_estimate/1073741824 pga_gb, pga_target_factor,
       estd_pga_cache_hit_percentage FROM v$pga_target_advice ORDER BY pga_target_factor;
```

### Branch A — SPACE: tablespace near/at its autoextend ceiling

Pick ONE (or both) per site policy. **AS SYSDBA not required** if `dba_ai_conn`
holds `ALTER TABLESPACE` / `ALTER DATABASE`.

```sql
-- A1) Add a new datafile (smallfile tablespace). Set MAXSIZE, don't use UNLIMITED.
ALTER TABLESPACE <TBS_NAME>
  ADD DATAFILE '<+DATA or /path>/<tbs>_NN.dbf' SIZE 8G
  AUTOEXTEND ON NEXT 256M MAXSIZE 32G;

-- A2) Raise the ceiling on an existing autoextensible datafile instead.
ALTER DATABASE DATAFILE '<full path or +DG file name>'
  AUTOEXTEND ON NEXT 256M MAXSIZE 64G;

-- A3) Bigfile tablespace (single file): resize the one file.
ALTER TABLESPACE <BIGFILE_TBS> RESIZE 200G;
```
> **OMF / ASM**: with `db_create_file_dest` set you may omit the filename:
> `ALTER TABLESPACE <TBS> ADD DATAFILE SIZE 8G AUTOEXTEND ON MAXSIZE 32G;`
> **Data Guard**: with `STANDBY_FILE_MANAGEMENT=AUTO` the new file is created on the
> standby automatically via redo — ensure standby space first.
> **23ai vs 19c**: `ALTER TABLESPACE/DATABASE ... DATAFILE` syntax is identical.
> If you hit the per-DB file limit, raise it: `ALTER SYSTEM SET db_files=<n> SCOPE=SPFILE SID='*';` (static — needs restart; see Branch D).

**Verify**: re-run the headroom query above — `used_pct_max` drops; `ceiling_gb` rose.
**Rollback**: an over-large add can be dropped while empty:
`ALTER TABLESPACE <TBS> DROP DATAFILE '<file>';` (only if it holds no used extents).

### Branch B — FRA: `db_recovery_file_dest_size` near 100%

```sql
-- First try to RECLAIM (cheaper than growing): back up + delete obsolete/expired
-- via the backup-and-recovery skill, and confirm reclaimable space:
SELECT percent_space_reclaimable FROM v$recovery_area_usage;

-- If still tight, grow the FRA (dynamic — no restart). Confirm OS/ASM space first.
ALTER SYSTEM SET db_recovery_file_dest_size = 200G SCOPE=BOTH SID='*';
```
> Identical on 19c/23ai. On Data Guard the FRA sizes are per-database — size each.
> Prefer reclaiming archivelogs/backups (see backup-and-recovery `#crosscheck`/
> retention) before growing, or you just delay the next fill.

### Branch C — SESSIONS / PROCESSES near the configured limit

`processes` is a **static** parameter (restart required); `sessions` derives from it
(or set explicitly). `db_files` is also static.

```sql
-- Static — takes effect after a (rolling, on RAC) restart. See Branch D.
ALTER SYSTEM SET processes = 1000 SCOPE=SPFILE SID='*';
-- sessions defaults to ~ (1.5*processes)+22; set explicitly only if you must:
ALTER SYSTEM SET sessions = 1524 SCOPE=SPFILE SID='*';
```
> Size from peak `max_utilization` in `v$resource_limit` + headroom, not guesswork.
> On RAC keep `SID='*'` and restart instances **one at a time** (rolling).

### Branch D — restart to apply a static parameter (single-instance vs RAC vs DG)

```bash
# Single instance (AS SYSDBA, interactive — operator-supplied, never auto):
sqlplus / as sysdba <<'EOF'
SHUTDOWN IMMEDIATE;
STARTUP;
SHOW PARAMETER processes;
EOF

# RAC — rolling, one instance at a time (no full outage):
srvctl stop instance -db <db_unique_name> -instance <inst1>
srvctl start instance -db <db_unique_name> -instance <inst1>
# verify, then repeat for inst2, inst3 ...
srvctl status database -db <db_unique_name>

# Data Guard — apply the SAME static change on the standby's spfile too, then
# restart the standby in its normal role (MOUNT for physical standby) during a
# coordinated window. Do not diverge primary/standby static parameters.
```

### Branch E — MEMORY (SGA / PGA) sizing

Only act if the advisors (diagnostics above) show benefit. `sga_target`,
`pga_aggregate_target` are dynamic within `sga_max_size`/`memory_max_target`;
raising `sga_max_size` is static.

```sql
ALTER SYSTEM SET pga_aggregate_target = 8G  SCOPE=BOTH SID='*';   -- dynamic
ALTER SYSTEM SET sga_target           = 24G SCOPE=BOTH SID='*';   -- dynamic (<= sga_max_size)
-- Raising the hard ceiling is static (restart, Branch D):
ALTER SYSTEM SET sga_max_size = 32G SCOPE=SPFILE SID='*';
```
> Ensure host has the RAM (and HugePages on Linux sized for the new SGA) before
> raising — an oversized SGA that the OS can't back causes ORA-04031 / swap death.

### Branch F — out of host headroom entirely (scale-out)

If CPU/RAM are exhausted at the host level, this leaves the DB layer: add a RAC node,
move to a bigger host, or rebalance with services. That is owned by the **RAC / HA**
skill — record the recommendation, open the change, and hand off. Do not attempt a
node add from this skill.

**Post-provision verification (all branches)**: re-run
`run_report.sh --report recommendation` — the CRIT/WARN line you acted on should
clear; capture a fresh space snapshot (`capture_space_snapshot.sh --execute`) so the
forecast sees the new ceiling.

---

## #sla-source — Wire an authoritative availability (outage) source

**Why T3**: this is a **design / integration** decision, not a script action. The
`sla_uptime_report.sql` ships with a deliberately conservative **MTTR-proxy**
(it charges 15 min of downtime per observed instance restart in the alert log).
That is a reasonable default but it is an **estimate**, not audited availability.
For SLA reporting that survives an audit you must feed **measured** outage windows.

**Options (choose per your tooling)**:
1. **CMDB / ITSM outage feed (best)**: maintain planned+unplanned outage windows in
   ServiceNow/Jira/etc. Land them in a small table the report can read:
   ```sql
   CREATE TABLE cpr_outage (
     outage_id   NUMBER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
     db_name     VARCHAR2(64) NOT NULL,
     start_time  DATE NOT NULL,
     end_time    DATE NOT NULL,
     planned     CHAR(1) DEFAULT 'N' CHECK (planned IN ('Y','N')),
     ticket      VARCHAR2(32),
     note        VARCHAR2(256)
   );
   ```
   Then compute availability as `1 - SUM(unplanned downtime)/window` and exclude
   planned windows per your SLA definition. (Extend `sla_uptime_report.sql` to read
   `cpr_outage` when present — keep the MTTR proxy as the fallback.)
2. **OEM availability**: pull from `MGMT$AVAILABILITY_HISTORY` in the OEM repository
   (owned by the OEM/tooling skill) and import windows into `cpr_outage`.
3. **Clusterware/CRS history** (RAC): `crsctl` resource state history for instance
   up/down, reconciled into `cpr_outage`.

**Verify**: with `cpr_outage` populated, the SLA report's `availability_pct` matches
your ITSM monthly figure within rounding; planned windows are excluded as agreed.

> **19c/23ai**: all of the above (IDENTITY columns, the views named) exist on both
> releases. Keep `cpr_outage` release-neutral so a standby/clone stays compatible.

---

## NOT in this file (routed to other skills)

- Executing **backups / retention reclaim** to relieve FRA -> `oracle-dba-backup-and-recovery`
  (`#crosscheck`, retention). This skill only *recommends* it.
- **RAC node add / scale-out**, services, interconnect -> the RAC / HA skill.
- **Segment shrink / reorg / ILM tiering** to reclaim space -> the space/storage skill.
- **SQL/plan tuning** to reduce resource demand -> the performance-tuning skill.

When in doubt, runbook — and route provisioning to a human with an approval token.
