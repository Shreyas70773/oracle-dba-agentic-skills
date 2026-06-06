---
name: oracle-dba
description: >
  USE THIS SKILL FOR ANY Oracle DBA request — backup, recovery, RMAN, Data Pump,
  patching, upgrades, performance/tuning, AWR/ADDM, RAC, Data Guard / HA, ASM /
  storage, tablespaces, users / security / privileges, auditing, TDE / encryption,
  PDB / multitenant, parameters / spfile, redo / undo, statistics, jobs / scheduler,
  monitoring / alerting, capacity, networking / listener, cloning / refresh, golden
  gate / replication, character sets / globalization, or ANY ORA-/RMAN- error —
  EVEN IF the user does not name a specific task or tool. This is the master
  orchestrator: it ROUTES the request to the correct oracle-dba domain skill and
  always loads the oracle-dba-common foundation first. Enforces the global autonomy
  policy: T1 self-executes (read-only), T2 self-executes only with --dry-run default
  + explicit --execute (max self-execute tier), T3 is runbook-only + human approval
  token. When in doubt, route and runbook — never improvise a destructive action.
---
# Oracle DBA — Master Orchestrator

This is the entry point for the Oracle DBA skill library. It does not perform tasks
itself; it (1) loads the shared **`oracle-dba-common`** foundation, (2) classifies
the request, (3) routes to the right **`oracle-dba-<domain>`** skill, and (4) enforces
the global tier/autonomy policy on every action.

Target environment (ground truth, inherited from `_common`):
- OS: Linux (`.sh`) **and** Windows (`.ps1`) for every OS-level task.
- Oracle 19c and 23ai, Enterprise Edition. Topology: single-instance, RAC, and Data Guard. On-prem.
- In-DB work: SQLcl MCP server, saved named connection **`dba_ai_conn`** (least-privilege; never SYS/SYSTEM).
- Host-boundary work (RMAN, Data Pump, `dgmgrl`, `srvctl`, `crsctl`, `ggsci`/`adminclient`,
  recovery): a guarded **`oracle-dba-ops`** MCP server **or** the shipped `.sh`/`.ps1`
  wrappers. SQLcl MCP is in-DB only (restrict level 4 = no host commands).
- Secrets: Oracle Wallet / external password store. **Never plaintext** anywhere.

> Build status: the **`_common`** foundation plus **8 task-domain skills** ship a routable
> `SKILL.md` with vetted scripts/sql/runbooks (see the routing table). The remaining
> domains in the routing table are **planned — not yet built as standalone skills** in
> this pilot; some have partial script/sql assets (and even a `runbooks.md`) but no
> routable `SKILL.md`. For a planned domain, fall back to `_common` contracts + a
> human-driven runbook — do not improvise an auto-executing script. Native MCP wiring:
> see `references/INTEGRATION-PLAYBOOK.md`.

---

## 1. How routing works

Every request follows the same loop:

1. **Load the foundation first.** Always read `_common/SKILL.md` and
   `_common/references/conventions.md`. These are the single source of truth for the
   connection contract (`dba_ai_conn`), wallet secret resolution, structured logging,
   exit codes, the tier banner, and the autonomy policy. Source the helpers in
   `_common/scripts/lib.sh` / `lib.ps1` — never reinvent connect/log/dry-run/approval logic.
2. **Classify the request** by intent and keywords (and any ORA-/RMAN-/CRS-/OGG- error
   code) into one of the domains in the routing table below.
3. **Route to the domain skill.** If it is **built**, hand off to its `SKILL.md`,
   read its `Scope & risk map`, and use its scripts/sql/runbooks. If it is
   **pilot-pending**, tell the user the domain is planned, and either solve it with
   `_common` contracts + a printed runbook, or decline an auto-execute that has no
   vetted script.
4. **Apply the tier policy** (section 3) to whatever action is selected. The tier is
   declared in the domain skill's risk map; honor it. When in doubt, runbook.
5. **A request can span domains.** Example: "patch the standby first, then switch over"
   routes to `patching-upgrades` (T3 standby-first runbook) **and**
   `data-guard-disaster-recovery` (T3 switchover runbook). Sequence the domains, keep
   each action at its declared tier, and never let a cross-domain convenience downgrade
   a T3 step.

### Routing table — built domains (route here, use the skill's scripts/runbooks)

| Domain skill (`name:`) | Path | Route here when the request is about… |
|------------------------|------|----------------------------------------|
| `oracle-dba-common` *(foundation)* | `_common/` | Always loaded first. Contracts: connection, secrets, logging, exit codes, tiers. Not a task domain. |
| `oracle-dba-backup-and-recovery` | `backup-and-recovery/` | RMAN backups (full/incr/archivelog), CONFIGURE, crosscheck/delete, recovery catalog, VALIDATE, Data Pump export/import, restore points, and all recovery (PITR/media/TSPITR/block/DR/cross-platform) — recovery is T3 runbook-only. |
| `oracle-dba-storage` | `space-storage-management/` | Tablespace/datafile add-resize-autoextend, temp/undo sizing & retention, archive-log/FRA/trace/listener-log reclaim, ASM status & disk add; shrink/drop/ILM/ASM-drop/undo-switch are T3. |
| `oracle-dba-patching-upgrades` | `patching-upgrades/` | RU/RUR, OPatch/opatchauto/datapatch, OJVM, conflict/merge/napply, rollback, GI/RAC rolling patch, standby-first DG patch, DST upgrade, AutoUpgrade, 19c→23ai upgrade, FPP — every binary apply/upgrade/rollback is T3. |
| `oracle-dba-rac-high-availability` | `rac-high-availability/` | Clusterware/GI, crsctl/srvctl/olsnodes/cluvfy, OCR/voting, SCAN/VIP, interconnect/Cache Fusion, services, TAF/AC/FAN, eviction/split-brain — OCR/voting restore, node add/remove, SCAN identity change, eviction remediation, AC rollout are T3. |
| `oracle-dba-data-guard-disaster-recovery` | `data-guard-disaster-recovery/` | Physical standby, redo transport/apply, lag/gap, broker (dgmgrl), switchover/failover, reinstate, standby build (active duplicate), ADG/DML redirect, FSFO+observer, snapshot/cascaded standby, protection modes, Far Sync — role changes are T3. |
| `oracle-dba-goldengate-replication` | `goldengate-replication/` | GoldenGate Extract/Replicat/Distribution/Manager status & start/stop, replication lag/heartbeat, trail-file inventory & purge, initial load/instantiation, supplemental logging, CDR conflict handling, MV replication refresh — restart/load/CDR-apply changes are T3. |
| `oracle-dba-cloning-refresh-migration` | `cloning-refresh-migration/` | RMAN DUPLICATE/clone, PDB clone & refreshable clone, snapshot/storage clone, Data Pump schema refresh (REMAP), non-prod refresh + masking/subsetting, TTS/XTTS + endian, ZDM to cloud, heterogeneous migration — every destructive clone/transport/cutover is T3. |
| `oracle-dba-performance-tuning-diagnostics` | `performance-tuning-diagnostics/` | Slow/hung DB, high CPU, AWR/ADDM/ASH, SQL tuning & plans, SQL Tuning Advisor/SPA, SPM baselines, optimizer stats/histograms, wait/latch/mutex contention, SGA/PGA memory, blockers/kill session, parallel exec, real-time SQL monitor, Database Replay, partitioning — every plan/parameter/memory/structural change is T3. |

### Routing table — pilot-pending domains (no standalone SKILL.md yet)

Route the request, name the domain, then fall back to `_common` contracts + a printed
runbook. Do **not** auto-execute without a vetted script. Some of these have partial
`scripts/`/`sql/` assets on disk but are **not** yet packaged as routable skills.

| Domain (planned) | Route here when the request is about… |
|------------------|----------------------------------------|
| `oracle-dba-monitoring-alerting` | Health checks, alert-log scraping, metric thresholds, OEM/agent, notifications. *(has `scripts/`/`sql/` assets and a `runbooks.md`, but no routable `SKILL.md` yet.)* |
| `oracle-dba-user-role-access-management` | Users, roles, profiles, privileges/grants, password policy, least-privilege reviews. |
| `oracle-dba-security-encryption-auditing` | Unified/standard/FGA audit, audit retention; TDE, wallet/keystore lifecycle, key rotation. |
| `oracle-dba-multitenant-cdb-pdb` | CDB/PDB create/clone/unplug/plug, open modes, lockdown profiles, resource plans. |
| `oracle-dba-flashback-technologies` | Flashback query/table/drop/transaction/database, restore points (logical recovery). |
| `oracle-dba-job-scheduling-automation` | DBMS_SCHEDULER jobs/programs/windows, chains, job monitoring. |
| `oracle-dba-capacity-planning-reporting` | Growth trending, forecasting, resource sizing, headroom reports. |
| `oracle-dba-networking-connectivity` | Listener, tnsnames, service registration, SCAN, connectivity troubleshooting. |
| `oracle-dba-routine-maintenance` | Stats gather, segment advisor, recurring housekeeping. |
| `oracle-dba-incident-problem-management` | Alert triage, RCA, AHF/TFA collection, incident runbooks. |
| `oracle-dba-provisioning-installation-configuration` | GI/DB software install, DBCA, response-file/silent installs, deprovisioning. |
| `oracle-dba-decommissioning-lifecycle-end` | Retire/decommission DB, archive, teardown. |
| `oracle-dba-advanced-features` | Globalization/NLS/charset, partitioning, in-memory, and other advanced options. |
| `oracle-dba-cloud-autonomous-oci` | OCI / Autonomous Database operations. |
| `oracle-dba-enterprise-manager-oem-tooling` | OEM/Cloud Control administration & tooling. |
| `oracle-dba-exadata-engineered-systems` | Exadata / engineered-systems specifics. |

If a request does not obviously match a domain, classify by the dominant verb/object
(e.g. "slow query" → performance-tuning; "tablespace full" → storage; "standby behind"
→ data-guard) and state the routing decision before acting.

---

## 2. Built skills available now

- **`oracle-dba-common`** — `_common/SKILL.md`. The mandatory foundation. Defines
  `dba_ai_conn`, wallet secrets, the logging contract + canonical log paths, exit
  codes, the tier banner, and the autonomy policy. Helpers live in
  `_common/scripts/lib.sh` and `_common/scripts/lib.ps1`.
- **`oracle-dba-backup-and-recovery`** — RMAN backup family, CONFIGURE, validate,
  crosscheck+delete, catalog maintenance, Data Pump, restore points, and the plan-only
  T3 recovery runbooks.
- **`oracle-dba-storage`** (`space-storage-management/`) — tablespace/datafile/temp/undo
  sizing, archive-log/FRA/trace reclaim, ASM status & disk add; shrink/drop/ILM are T3.
- **`oracle-dba-patching-upgrades`** — patch observability & conflict analysis, datapatch
  reconcile, DST analysis, AutoUpgrade analyze/fixups; every binary apply/upgrade is T3.
- **`oracle-dba-rac-high-availability`** — cluster/interconnect/service/eviction
  diagnostics, OCR manual backup, instance/service start/stop/relocate, VIP/SCAN runtime
  ops; structural/recovery work is T3.
- **`oracle-dba-data-guard-disaster-recovery`** — DG status/lag/gap reports, broker
  health, apply restart; switchover/failover/reinstate/standby-rebuild are T3.
- **`oracle-dba-goldengate-replication`** — process status, lag/heartbeat, trail
  inventory & purge, supplemental-logging readiness, MV refresh; restart/load/CDR are T3.
- **`oracle-dba-cloning-refresh-migration`** — migration/clone readiness & prechecks,
  Data Pump schema refresh; every destructive clone/transport/cutover is T3.
- **`oracle-dba-performance-tuning-diagnostics`** — perf triage, AWR/ADDM/ASH/top-SQL/
  blocker/plan/SQL-monitor read-only diagnostics, gather stats / autotask toggle / kill
  ONE session / SPM load-toggle / SQL Tuning Advisor run / SPA EXPLAIN trial (T2); every
  plan/profile/index/parameter/memory/structural remediation and Database Replay is T3.

See `MANIFEST.md` for per-skill task counts, tier distribution, and automation coverage;
`INSTALL.md` for deployment + MCP wiring; `references/INTEGRATION-PLAYBOOK.md` for the
native two-MCP architecture.

---

## 3. Global tier / autonomy policy (hard rule)

This applies to **every** action in **every** domain. The maximum tier any skill may
self-execute is **T2**. The tier is declared in each domain skill's risk map and in
the script's banner; honor it.

| Tier | Class | Self-execute? | Required guards |
|------|-------|---------------|-----------------|
| **T1** | Observe — read-only (monitoring, health/space/AWR reports, status, list operations) | Yes, freely | Structured `log_event` only. |
| **T2** | Reversible / low blast-radius (scheduled backups, RMAN CONFIGURE, crosscheck+delete within retention, Data Pump export, add/resize datafile, gather stats, service start/stop) | Yes, **gated** | `--dry-run` is the **DEFAULT** (previews, changes nothing); explicit `--execute` required to act; full structured logging; precheck before + postcheck after. Destructive sub-actions add a second confirm flag (e.g. `--confirm-overwrite`, `--confirm-drop`). **Capped here — nothing self-executes above T2.** |
| **T3** | Destructive / recovery / HA / structural (any restore or recover; Flashback Database; switchover/failover; binary patch/upgrade/rollback; OCR/voting restore, node add/remove; drops; `DELETE FORCE`; clone/transport/cutover) | **NEVER** | Emit a **runbook** (print exact commands for a human) and gate with `require_approval_token` (a real change ticket/token; placeholders rejected). On no token: print the runbook pointer, log `outcome=blocked`, exit `ERR_APPROVAL` (6). SYSDBA/root are T3-only, interactively-supplied exceptions. |

Mechanics every skill obeys:
- **Dry-run default (T2+):** wire `require_dry_run` / `Require-DryRun`; with no flags the
  script previews and exits `0`. `--execute` flips to act-after-precheck, verify-with-postcheck.
- **Approval token (T3):** `require_approval_token <skill> <task> <runbook> [token]`;
  never log the token; never auto-execute a T3 step.
- **Logging + exit codes:** one `key=value` line per event to the canonical path
  (`/var/log/oracle-dba/<skill>/` Linux, `C:/ProgramData/oracle-dba/logs/<skill>/`
  Windows); `0` is the only success code; documented non-zero codes for every failure.
- **Secrets:** wallet only. `connect_db` and `log_event` refuse/redact anything that
  looks like a credential (`ERR_SECRET` = 8).
- **Idempotency:** detect "already done" and exit `0` with `outcome=noop`.

**When in doubt, runbook.** If a task cannot be made safe at or below T2, do not ship
an auto-executing script — downgrade it to a printed runbook for a human operator.

---

## 4. Documents in this directory

- `MANIFEST.md` — inventory of every built skill: tasks, T1/T2/T3 distribution, and
  scripted-vs-runbook automation coverage; per-domain built/pending status; known gaps.
- `INSTALL.md` — how to drop the tree into `.claude/skills/`, register the SQLcl MCP
  server (and the planned `oracle-dba-ops` host server), save the least-privilege
  wallet-backed `dba_ai_conn`, and schedule the T1/T2 cron jobs (validate on a non-prod
  clone first).
- `references/INTEGRATION-PLAYBOOK.md` — the native two-MCP architecture (SQLcl MCP for
  in-DB work + a custom guarded `oracle-dba-ops` MCP for the host boundary), with
  per-section confidence flags.
