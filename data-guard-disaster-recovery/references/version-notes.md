# Data Guard / DR - Oracle 19c vs 23ai deltas

Behavioural differences between **Oracle 19c** and **23ai** (Enterprise Edition,
single-instance + Data Guard, on-prem) that affect the scripts, SQL, and runbooks
in this skill. All SQL/RMAN here is written to run on **both** editions; where a
construct differs it is branched or called out in the runbook step. Verify on the
actual target before a T3 change - record any newly observed delta here.

> Ground rule: the **role-transition commands themselves are unchanged**
> (`dgmgrl SWITCHOVER/FAILOVER/REINSTATE/CONVERT`, `ALTER DATABASE RECOVER
> MANAGED STANDBY DATABASE ...`, `ALTER DATABASE ACTIVATE/CONVERT/COMMIT TO
> SWITCHOVER ...`). The deltas below are about defaults, multitenant scope,
> broker richness, transport efficiency, and feature breadth - not the core
> verbs.

## 1. Multitenant / CDB scope
- **19c**: CDB is the default but **non-CDB is still supported**. Data Guard
  operates at the CDB level; PDBs follow the CDB role.
- **23ai**: **CDB-only** - non-CDB architecture is desupported. Every DG database
  is a CDB; note PDB open states before a transition and re-open them after. Some
  DG operations (data-loss assessment, certain broker reporting) expose more
  per-PDB detail in 23ai.
- **Skill impact**: the runbooks' universal pre-flight item 9 (note PDB open
  states) is mandatory on 23ai. The status SQL reads `V$PDBS`; it is benign on a
  19c non-CDB (no PDBs reported).

## 2. RMAN active duplicate FOR STANDBY (`#standby-build`)
- **19c**: `DUPLICATE TARGET DATABASE FOR STANDBY FROM ACTIVE DATABASE` defaults
  to **image-copy / direct datafile** transport over the network.
- **23ai**: active duplicate defaults to **`USING BACKUPSET`** transport (more
  efficient and compressible over the wire); the `FROM ACTIVE DATABASE` form in
  the runbook is accepted on both. If you need the old behaviour on 23ai, request
  it explicitly. Confirm the observed transport in the RMAN output during a build.
- **Skill impact**: `#standby-build` Step 2 notes this; no command change is
  required for either version, but expect different network/throughput
  characteristics and log lines.

## 3. Data Guard broker (`dgmgrl`) richness
- **Create/enable/edit syntax is identical** across 19c and 23ai
  (`CREATE CONFIGURATION`, `ADD DATABASE`, `EDIT DATABASE ... SET PROPERTY`,
  `ENABLE/DISABLE CONFIGURATION`, `SHOW CONFIGURATION [LAG] [VERBOSE]`).
- **23ai**: richer `VALIDATE DATABASE` output (more readiness checks surfaced),
  cleaner per-PDB awareness, and more detailed `SHOW` reporting. `dg_broker_config`
  parses the same `SHOW`/property output on both; the extra 23ai lines are
  additive and do not break the grep-based idempotency check.
- **Skill impact**: `#dg-setup` Step 4 and the broker diagnostics work unchanged;
  treat extra 23ai `VALIDATE` findings as additional gates to clear.

## 4. FSFO observer (`#fsfo`, `scripts/dg_observer`)
- **19c**: supports **multiple registered observers** (one master, others
  standby) - `START OBSERVER '<name>' IN BACKGROUND FILE IS '<path>'`,
  `SHOW OBSERVER`, `STOP OBSERVER [ALL|'<name>']`. Named-observer syntax available.
- **23ai**: multi-observer registration/management is **cleaner and better
  surfaced** (still the same `START/STOP/SHOW OBSERVER` verbs). Per-PDB FSFO
  nuances may appear in reporting.
- **Skill impact**: `dg_observer.{sh,ps1}` uses the common `START/STOP/SHOW
  OBSERVER` verbs and the optional `--name`/`--config-file`, valid on both. The
  runbook `#fsfo` recommends a dedicated observer host and a second observer on
  both versions.

## 5. Active Data Guard - DML redirection
- **19c**: `ADG_REDIRECT_DML` introduced. Enable per session
  (`ALTER SESSION ENABLE ADG_REDIRECT_DML;`) or system-wide; DML on the read-only
  ADG standby is transparently shipped to the primary. Statement support is
  comparatively narrow.
- **23ai**: DML redirection is **broadened and more automatic** (wider statement
  coverage, less manual session toggling needed). Confirm the exact level for your
  workload before relying on it.
- **Skill impact**: the **open-mode toggle** (READ ONLY WITH APPLY) the T2 script
  performs is **identical** on both versions; only the breadth of redirected DML
  differs. `#active-dg` calls this out; the licensing gate (ADG is a separately
  licensed EE option = read-only **with apply**) applies to both.

## 6. Cascaded / real-time cascade
- Both versions: cascading standby must be **physical** and forwards redo only in
  the standby role; `VALID_FOR=(STANDBY_LOGFILES,STANDBY_ROLE)` on the forwarding
  dest is the key, and the broker models cascade via `RedoRoutes`.
- **23ai**: `RedoRoutes` and multi-tier topologies are better surfaced in broker
  reporting; the manual `log_archive_dest_n` forwarding form in `#cascaded-standby`
  works unchanged on both.

## 7. Diagnostic views
- Common to both: `V$DATABASE`, `V$DATAGUARD_STATS`, `V$ARCHIVE_GAP`,
  `V$MANAGED_STANDBY`, `V$ARCHIVE_DEST_STATUS`, `V$STANDBY_LOG`, `V$RESTORE_POINT`,
  `V$DATAGUARD_CONFIG`.
- **23ai**: `V$DATAGUARD_PROCESS` and related views give a more detailed
  process/lag picture than 19c's `V$MANAGED_STANDBY`-centric view. The status SQL
  in this skill relies on the views present in **both** (it does not hard-require a
  23ai-only view); if a 23ai-only view would add value, branch on version rather
  than assuming it exists on 19c.

## 8. Protection modes & transport
- Protection-mode verbs (`EDIT CONFIGURATION SET PROTECTION MODE AS
  MaxAvailability|MaxPerformance|MaxProtection`, `LogXptMode='SYNC'|'ASYNC'`,
  `FastStartFailoverLagLimit`) are **identical** across 19c and 23ai. No
  version-specific syntax in `#fsfo`. (Protection-mode changes remain T3 / runbook;
  `dg_broker_config` refuses them.)
