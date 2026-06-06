# Oracle DBA - Enterprise Manager (OEM) / Tooling: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (STRUCTURAL / HA / HIGH-STAKES).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs an OEM/Cloud Control upgrade. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not start/stop the OMS, do not run the installer,
> do not touch the repository schema.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** (read-only repository probes, optimizer stats, scheduler-job
  control) goes through the SQLcl MCP server using the saved named connection
  **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step explicitly says
  `AS SYSDBA`** (e.g. repository datafile recovery or a `STARTUP`). When SYSDBA is
  required the operator supplies that privileged connection **interactively** — it is
  never the default and never auto-executed.
- **OMS / agent control** uses **`emctl`** (`$OMS_HOME/bin/emctl`, `$AGENT_HOME/bin/emctl`)
  and **`emcli`** with a **pre-established, wallet-backed session**. The installer is
  `./emInstaller` / `em13xxx.bin` / `setup.exe`, and Java-based wizards. **NEVER** put
  `sys/password@db` or SYSMAN passwords on any command line. Repository credentials
  resolve from the Oracle Wallet via an alias, or are supplied interactively at the
  installer prompt — never echoed into a script, env var, or this runbook.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<OMS_HOME>`, `<SYSMAN_PWD>` are
  values you substitute interactively, **not** stored secrets.
- **Logging**: when an operator drives this from a wrapper, log each significant
  event with `log_event oem oem-upgrade T3 false <outcome> ...`. Canonical paths:
  - Linux:   `/var/log/oracle-dba/oem/oem.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/oem/oem.log`
- **Approval gate (every section)**. Before any structural step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token oem oem-upgrade \
    ".claude/skills/oracle-dba/enterprise-manager-oem-tooling/references/runbooks.md#oem-upgrade" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill oem -Task oem-upgrade `
    -RunbookPath ".claude/skills/oracle-dba/enterprise-manager-oem-tooling/references/runbooks.md#oem-upgrade" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: this skill targets Enterprise Manager **Cloud Control 13.5** (the
  long-term release running on a **19c** repository) and **EM 24ai** (the rename of
  Cloud Control, running on a **23ai** repository), Enterprise Edition, single-instance
  and Data Guard, on-prem. EM is a **separately versioned product** from the database;
  the *repository database* version (19c vs 23ai) drives the DB-side notes, while the
  *EM/OMS* version (13.5.x vs 24ai) drives the installer/`emctl` notes. Per-version
  deltas are flagged inline and consolidated in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed with all monitoring stakeholders — the
       OMS is **down** for the duration, so monitoring/alerting/blackouts pause.
2. [ ] **Full repository DB backup** taken and verified (`backup-and-recovery` skill):
       a guaranteed restore point **and** an RMAN level-0 + archivelog backup. This is
       the only true rollback for the irreversible repository schema upgrade.
3. [ ] **OMS + agent software backups**: `emctl exportconfig oms` (Software Library +
       config), filesystem copy of `<OMS_HOME>`, `gc_inst`, and the Software Library.
4. [ ] **Certification check**: confirm the target EM version certifies your repository
       DB version, OS, and JDK on My Oracle Support (the EM certification matrix). A
       repository on a **desupported** DB release must be upgraded FIRST (see §2).
5. [ ] **Free space** confirmed: repository SYSAUX/MGMT tablespaces (upgrade adds
       objects), `<OMS_HOME>` filesystem, `/tmp`, and the staging area for the installer.
6. [ ] **Prerequisite/health checks pass**: run the EM pre-upgrade console / repository
       prerequisite checks and `emdiag`/repvfy if available; resolve all blockers.
7. [ ] **Right environment**: triple-check you are on the **OMS host** (not an agent
       host), the correct `<OMS_HOME>`/`<AGENT_HOME>`/`ORACLE_HOME`, and the right
       repository DB (`emctl config oms -list_repos_details`).
8. [ ] **Data Guard / RAC awareness**: if the repository DB is on Data Guard, decide
       whether to upgrade in place and re-sync the standby afterward; if multi-OMS,
       you upgrade the **first (primary) OMS**, then **additional OMSes**.
9. [ ] **Communication & rollback plan**: declare maintenance start; have the rollback
       section open; confirm who reinstates the guaranteed restore point if needed.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | OEM / Cloud Control upgrade (OMS + repository) | [`#oem-upgrade`](#oem-upgrade) | OMS software + SYSMAN repository schema upgrade |
| 2 | Repository DB upgrade prerequisite (19c->23ai under EM) | [`#repo-db-upgrade`](#repo-db-upgrade) | upgrade the *repository database* to a certified release |
| 3 | OMS / repository disaster recovery (rebuild / restore) | [`#oem-dr`](#oem-dr) | restore OMS + repository from backup; failed-upgrade recovery |
| 4 | Destructive repository administration (escape hatches) | [`#repo-destructive`](#repo-destructive) | DROP SYSMAN, AQ/loader reset, purge-policy redesign, repo move |

---

<a id="oem-upgrade"></a>
## 1. OEM / Cloud Control upgrade (OMS + repository) — TIER 3

**Anchor:** `#oem-upgrade` · **task-id:** `oem-upgrade` · **map level:** L3 (Partial automation)

### When it applies
Upgrading **Enterprise Manager Cloud Control** (the OMS middle tier **and** the SYSMAN
repository schema) to a new major release — e.g. **13.5.x -> EM 24ai** — or applying a
major in-place EM RU that the OMSPatcher/installer drives. This is **structural**: the
upgrade rewrites the SYSMAN repository schema (irreversible without restore) and
replaces the OMS binaries. The whole monitoring estate is **blind** while the OMS is
down, so a maintenance window and pre-staged blackouts are mandatory.

> This is **NOT** a database upgrade. The *repository database* version is a
> prerequisite (see §2 `#repo-db-upgrade`). Here we upgrade the **EM product** that
> *uses* that database.

### Decision tree — which path?
- **In-place upgrade** (same hosts, new `<OMS_HOME>` created by the installer): the
  default for 13.5 -> 24ai when the repository DB is already on a certified release.
- **Repository DB not certified for the target EM** -> do §2 (`#repo-db-upgrade`) FIRST,
  then return here.
- **Multi-OMS HA topology** -> upgrade the **first OMS** (which upgrades the repository),
  then each **additional OMS** in turn; a Software Load Balancer fronts them.
- **Failed/aborted upgrade** -> stop, do not retry blindly; go to §3 (`#oem-dr`).

### Pre-flight checklist (in addition to the universal list)
- [ ] Target EM version downloaded, checksum-verified, and **staged** on the OMS host;
      the matching **agent software** for one-off/managed agent upgrades is staged too.
- [ ] **Repository DB is on a certified release** for the target EM (else §2 first).
- [ ] **`emctl exportconfig oms`** completed and the export file copied off-host.
- [ ] **Guaranteed restore point** created on the repository DB (see `backup-and-recovery`
      `restore_point.sh create`) AND a fresh RMAN level-0 + archivelog backup verified.
- [ ] All **management agents** are reachable and at a version the target OMS supports
      (older agents keep working post-upgrade; plan their upgrade afterward).
- [ ] **Software Library** is on shared/again-restorable storage and backed up.
- [ ] No active jobs/blackouts you cannot pause; **plan a global blackout** so the
      OMS-down period does not raise false target-down alerts downstream.
- [ ] Approval token in hand. Gate with
      `require_approval_token oem oem-upgrade ...#oem-upgrade`.

### Step 0 — Capture current state (read-only, safe)
```bash
# On the OMS host. emctl from $OMS_HOME/bin. All read-only.
emctl status oms -details                 # OMS + repo connect details, console URL
emctl config oms -list_repos_details      # which repository DB this OMS uses
$OMS_HOME/OMSPatcher/omspatcher lspatches  # current OMS patch inventory (13.5+)
emcli login -username=<EM_ADMIN>           # wallet/SSO-backed; password entered interactively
emcli get_targets -format=name:csv | wc -l # rough managed-target count (sanity baseline)
```
```sql
-- via dba_ai_conn (read-only): repository identity + SYSMAN footprint baseline.
@.claude/skills/oracle-dba/enterprise-manager-oem-tooling/sql/repository_health.sql
@.claude/skills/oracle-dba/enterprise-manager-oem-tooling/sql/repository_dictionary.sql
SELECT version_full FROM product_component_version WHERE product LIKE 'Oracle Database%'; -- 23ai: version_full; 19c: also has 'version'
```

### Step 1 — Pre-upgrade checks & blackout (read-only / reversible)
```bash
# Pause monitoring noise during the OMS-down window (reversible: stop_blackout).
emcli create_blackout -name="EM_UPGRADE_<CHG>" -reason="OEM upgrade <CHG>" \
  -add_targets="<oms_host>:host;<repo_db>:oracle_database" -schedule="duration:-1"

# Repository optimizer stats freshen-up improves the upgrade SQL (supported path).
# (The T2 wrapper does this safely: repository_admin.sh gather-stats --execute)

# Run the installer's PREREQ-only pass (no changes). 24ai installer / 13.5 installer:
./em24ai_<platform>.bin -silent -prereqCheck   # or the GUI "Run Prerequisite Checks"
```
> **EM 24ai vs 13.5 delta:** 24ai bundles a newer JDK and tightens the certification
> matrix; the prereq pass enforces the repository DB / OS / JDK floor. 13.5 prereqs are
> looser. Record the exact prereq output in the change ticket. See `version-notes.md`.

### Step 2 — Stop the OMS (reversible up to this point)
```bash
emctl stop oms -all       # stops OMS + Admin Server + (optionally) Node Manager
emctl status oms          # confirm DOWN before the installer touches anything
# Leave the repository DB UP — the upgrade runs SQL against it.
```
> **POINT OF NO EASY RETURN:** once the installer begins the **repository schema
> upgrade**, rollback means **restore from backup** (§3). Confirm Step 0/pre-flight
> backups are valid before proceeding.

### Step 3 — Run the upgrade installer (STRUCTURAL — token required)
```bash
# GUI (recommended for a first/complex upgrade) — X11/VNC to the OMS host:
./em24ai_<platform>.bin      # 24ai;  for 13.5: ./em13500_<platform>.bin
#   -> choose "Upgrade an existing Enterprise Manager system"
#   -> point at the existing <OMS_HOME>; installer creates a NEW <NEW_OMS_HOME>
#   -> enter SYS and SYSMAN passwords INTERACTIVELY at the prompts (never on argv)
#   -> the installer: copies binaries, upgrades the SYSMAN repository schema,
#      reconfigures gc_inst, redeploys plug-ins, and restarts the OMS.

# Silent alternative (CI/repeatable) — secrets via a response file with restrictive
# perms that you delete immediately after, NEVER committed:
./em24ai_<platform>.bin -silent -responseFile /secure/upgrade.rsp
```
- The installer drives all repository DDL/PLSQL itself; **do not** hand-run repository
  upgrade SQL. If it pauses for a manual repository step, follow its on-screen text.
- For **multi-OMS**: this is the first OMS. After it completes, run the installer on
  each **additional OMS** in "upgrade additional OMS" mode.

### Step 4 — Post-upgrade verification
```bash
# Use the NEW <OMS_HOME>/bin/emctl from here on.
emctl status oms -details                  # expect UP; note the new version/URL
$NEW_OMS_HOME/OMSPatcher/omspatcher lspatches
emcli login -username=<EM_ADMIN>           # interactive password
emcli get_targets -format=name:csv | wc -l # target count matches the Step-0 baseline
emctl status agent                          # on the local agent host(s)
```
```sql
-- via dba_ai_conn (read-only): repository upgraded cleanly, no INVALID SYSMAN objects.
SELECT COUNT(*) AS sysman_invalid FROM dba_objects WHERE owner='SYSMAN' AND status='INVALID';
@.claude/skills/oracle-dba/enterprise-manager-oem-tooling/sql/repository_health.sql
-- Expect: KEYVAL loader_backlog small/draining, no repository errors.
```
- [ ] EM console loads at the new URL; log in succeeds.
- [ ] **STOP the upgrade blackout** once targets report healthy:
      `emcli stop_blackout -name="EM_UPGRADE_<CHG>"` (or `manage_blackout.sh stop`).
- [ ] Re-run `repository_admin.sh gather-stats --execute` (fresh stats on the new schema).
- [ ] Plan & schedule **management-agent upgrades** (Setup -> Manage Cloud Control ->
      Upgrade Agents) — agents keep working at old versions but upgrade them on a plan.
- [ ] `log_event oem oem-upgrade T3 false ok ...` recorded; downtime metric emitted.

### Diagnostics (when something goes wrong)
- **Installer logs**: `<NEW_OMS_HOME>/cfgtoollogs/*`, `oraInventory/logs/*`, and the
  EM **`emctl`** trace under `<OMS_HOME>/gc_inst/em/EMGC_OMS1/sysman/log/` (`emoms*.log`,
  `emoms.trc`).
- **Repository upgrade SQL errors**: the installer reports the failing step; inspect
  with `repvfy` / `emdiag` (`emdiagkit`) against the repository, and
  `SELECT * FROM dba_errors WHERE owner='SYSMAN';`.
- **OMS won't start**: `emctl status oms -details`; check the Admin Server / WebLogic
  logs under `gc_inst`; verify the repository DB is OPEN and the listener is up
  (`tnsping`); confirm SYSAUX/MGMT tablespaces are not full (FRA/space monitoring).
- **Agents not uploading**: `emctl status agent`, `emctl upload agent`,
  `emctl pingOMS agent`; check the agent's `emd.properties` REPOSITORY_URL.
- **Loader backlog growing** (repository can't keep up): `repository_health.sql`
  `KEYVAL repo_loader_backlog`; freshen stats; check `gc$loader_qstats`.

### Rollback / abort guidance
- **Before Step 3 (installer started repo upgrade)**: simply `emctl start oms` on the
  **old** `<OMS_HOME>` — nothing structural changed.
- **After the repository schema upgrade began / failed mid-way**: the SYSMAN schema is
  partially upgraded and **cannot be downgraded**. Recovery = **restore the repository
  DB** to the pre-upgrade guaranteed restore point / RMAN backup and **restore the OMS
  filesystem** + `emctl importconfig oms` from the Step-0 export. See §3 (`#oem-dr`).
- **Never** attempt to "re-run" a failed upgrade against a half-upgraded repository
  without Oracle Support guidance — log an SR with the installer + repvfy logs.
- Capture the exact failure, then proceed to §3 with the same approval token.

---

<a id="repo-db-upgrade"></a>
## 2. Repository DB upgrade prerequisite (e.g. 19c -> 23ai) — TIER 3

**Anchor:** `#repo-db-upgrade` · **task-id:** `oem-repo-db-upgrade`

### When it applies
The target EM release does **not certify** your current repository database version, so
the **repository database itself** must be upgraded (e.g. 19c -> 23ai) before §1. The DB
upgrade mechanics belong to the **`patching-and-upgrades`** skill; this section is the
**EM-specific wrapper** around it (stop the OMS, upgrade the DB, point EM back).

### Pre-flight (plus universal list)
- [ ] Confirm the certification: target EM version certifies the **target** DB version.
- [ ] Full repository DB backup + guaranteed restore point (rollback anchor).
- [ ] `emctl exportconfig oms` taken.
- [ ] AutoUpgrade / DBUA plan ready (delegate to `patching-and-upgrades` skill).
- [ ] Approval token. Gate: `require_approval_token oem oem-repo-db-upgrade ...#repo-db-upgrade`.

### Ordered steps
```bash
# 1) Quiesce EM so nothing writes to the repository during the DB upgrade.
emctl stop oms -all
emctl status oms                              # confirm DOWN

# 2) Upgrade the repository DATABASE (delegate to the patching-and-upgrades skill).
#    19c -> 23ai via AutoUpgrade (analyze first, then deploy). Do NOT improvise here;
#    follow patching-and-upgrades/references/runbooks.md for the exact AutoUpgrade flow.
#    java -jar autoupgrade.jar -config <cfg> -mode analyze
#    java -jar autoupgrade.jar -config <cfg> -mode deploy

# 3) Re-point / re-validate EM at the upgraded repository (connect string unchanged if
#    the SID/service is preserved; otherwise update with the OMS still down):
emctl config oms -store_repos_details \
  -repos_conndesc "<TNS_CONNECT_DESCRIPTOR>" -repos_user SYSMAN   # SYSMAN pwd entered interactively

# 4) Bring EM back up against the upgraded repository.
emctl start oms
emctl status oms -details
```
```sql
-- via dba_ai_conn (read-only): repository DB on the new release, SYSMAN intact.
SELECT version_full FROM product_component_version WHERE product LIKE 'Oracle Database%';
SELECT COUNT(*) AS sysman_invalid FROM dba_objects WHERE owner='SYSMAN' AND status='INVALID';
```
> **19c -> 23ai deltas that bite EM:** non-CDB is **desupported in 23ai** — if the
> repository was a non-CDB on 19c it must become a PDB; EM must be certified for the
> **CDB/PDB** repository topology. Some deprecated 19c parameters are removed in 23ai;
> the AutoUpgrade pre-checks (in `patching-and-upgrades`) flag them. See `version-notes.md`.

### Rollback / abort
- Before the DB upgrade `deploy` phase: just `emctl start oms` on the original DB.
- After: AutoUpgrade has its own restore (guaranteed restore point / Flashback);
  use it, then `emctl start oms` against the restored repository. Then return to §1
  only once a certified DB is in place.

---

<a id="oem-dr"></a>
## 3. OMS / repository disaster recovery (rebuild / restore) — TIER 3

**Anchor:** `#oem-dr` · **task-id:** `oem-dr`

### When it applies
The OMS host is lost, the repository is corrupt, or an upgrade (§1) failed mid-way and
left a half-upgraded SYSMAN schema. Recovery is **restore from backup**, not repair.

### Pre-flight (plus universal list)
- [ ] You have: the repository DB backup (RMAN / guaranteed restore point), the
      `emctl exportconfig oms` export, a filesystem copy of `<OMS_HOME>`/`gc_inst`, and
      the Software Library backup.
- [ ] You know the **target point**: for a failed upgrade, the **pre-upgrade** restore
      point; for media loss, the latest consistent backup.
- [ ] Approval token. Gate: `require_approval_token oem oem-dr ...#oem-dr`.

### Ordered steps (STRUCTURAL — token required; SYSDBA supplied interactively)
```bash
# 1) Stop everything that might write to the repository.
emctl stop oms -all       # if the OMS is reachable at all

# 2) Restore the REPOSITORY DATABASE to the pre-incident point.
#    Delegate the actual restore/flashback to backup-and-recovery runbooks:
#      - Flashback to guaranteed restore point  -> backup-and-recovery #pitr
#      - Media/full restore                      -> backup-and-recovery #media-recover
#    (Those are themselves TIER-3 and need their own approval/SYSDBA.)

# 3) Restore the OMS software + config.
#    a) New/repaired host: install the SAME EM version base, then:
emctl exportconfig  oms                          # (only on a healthy source, for reference)
emctl importconfig  oms -file <exportconfig_file> # re-apply OMS config to the restored binaries
#    b) Same host with intact <OMS_HOME>: restore gc_inst + Software Library from backup.

# 4) Re-point EM at the restored repository and start it.
emctl config oms -store_repos_details -repos_conndesc "<TNS>" -repos_user SYSMAN  # pwd interactive
emctl start oms
emctl status oms -details
```
```sql
-- via dba_ai_conn (read-only): repository consistent, SYSMAN valid, agents re-uploading.
SELECT COUNT(*) sysman_invalid FROM dba_objects WHERE owner='SYSMAN' AND status='INVALID';
@.claude/skills/oracle-dba/enterprise-manager-oem-tooling/sql/repository_health.sql
```
- [ ] Resynchronise agents: `emcli resyncAgent -agent=<agent>` (or `manage_targets.sh sync`).
- [ ] Clear the upgrade blackout once targets are healthy.
- [ ] Open an Oracle SR with the failed-upgrade logs if this followed a §1 failure.

### Rollback / abort
- DR **is** the rollback path; there is nothing further to roll back to. If the restore
  itself fails, escalate via the `backup-and-recovery` and `incident-management` skills
  and Oracle Support — do not improvise repository surgery.

---

<a id="repo-destructive"></a>
## 4. Destructive repository administration (escape hatches) — TIER 3

**Anchor:** `#repo-destructive` · **task-id:** `oem-repo-destructive`

### When it applies
Operations the **T2 `repository_admin.sh`/`.ps1` wrapper deliberately refuses** because
they are destructive or irreversible:
- **`DROP` of the SYSMAN repository schema** (`RepManager -action drop` / full repo drop).
- **Repository AQ / loader subsystem reset** (clearing `gc$loader_qstats`, re-creating
  queues) — done **only** under Oracle Support guidance.
- **Purge-policy redesign / mass purge** of historical metric data (changes data
  retention; can take hours and lock the repository).
- **Repository relocation / re-create** (`RepManager -action create` against a new DB).

### Why it is here, not in a script
Each of these either **deletes monitoring history irreversibly** or **drops the SYSMAN
schema**. None can be made safe at T2. The wrappers (`repository_admin.{sh,ps1}`) cover
only the reversible side (status, stats, pause/resume) and **route here** for the rest.

### Procedure (token required; SYSDBA / SYSMAN supplied interactively)
```bash
# Always: full repository backup + guaranteed restore point FIRST (universal pre-flight).
# DROP repository schema (e.g. before a clean re-create) — IRREVERSIBLE:
$OMS_HOME/sysman/admin/emdrep/bin/RepManager <repo_host> <port> <sid> \
  -action drop -dbUser SYS -dbRole SYSDBA      # SYS pwd entered interactively, never on argv

# RE-CREATE repository schema against a (new) database — STRUCTURAL:
$OMS_HOME/sysman/admin/emdrep/bin/RepManager <repo_host> <port> <sid> \
  -action create -dbUser SYS -dbRole SYSDBA
```
- **AQ/loader reset & purge-policy changes**: only with an Oracle SR and the exact
  steps Support provides for your EM version — they differ by release and are not
  reproduced here to avoid an out-of-date destructive recipe.

### Rollback / abort
- A dropped SYSMAN schema is gone — recovery is **restore from backup** (§3). This is
  why the guaranteed restore point + RMAN backup in pre-flight is non-negotiable.
- Purge operations are not undoable except by restore; confirm retention intent and the
  backup before starting.

---

## Cross-references
- DB-side restore/flashback for the repository: **`backup-and-recovery`** runbooks
  (`#pitr`, `#media-recover`, `#restore_point`).
- Repository **database** upgrade mechanics (AutoUpgrade/DBUA): **`patching-and-upgrades`**.
- ORA-600/RCA and Oracle SR handling for failed upgrades: **`incident-management`**.
- See `references/version-notes.md` for EM 13.5-vs-24ai and 19c-vs-23ai repository deltas.
