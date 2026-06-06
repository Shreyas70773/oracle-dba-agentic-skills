# Enterprise Manager (OEM) / Tooling - version notes (19c vs 23ai)

Scope of this file: behavioural deltas that matter to the OEM/Tooling skill. Two
independent version axes apply, and it is important not to conflate them:

1. **Repository database release** — **Oracle 19c (19.x)** vs **23ai (23.x)** EE. The
   OEM Management Repository is an ordinary Oracle DB hosting the **SYSMAN** schema; the
   skill's SQL and the in-DB parts of `repository_admin.{sh,ps1}` run against it.
2. **Enterprise Manager product release** — **Cloud Control 13.5.x** (the long-term
   release certified on a 19c repository) vs **EM 24ai** (the rebranded Cloud Control,
   certified on a 23ai repository). The `emcli` / `emctl` verbs and the upgrade
   installer are **EM-version-driven**, NOT database-version-driven.

Everything in this skill is written to run on BOTH repository releases. Where behaviour
differs, the wrapper branches or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **emcli / emctl verbs are EM-version-driven, not DB-version-driven.** Every verb this
  skill uses (`get_targets`, `add_target`, `delete_target`, `relocate_targets`,
  `resyncAgent`, `get_blackouts`, `create_blackout`, `stop_blackout`, `list_templates`,
  `create_template`, `apply_template`, `delete_template`, `export_template`, and
  `emctl status oms`) behaves identically whether the repository DB is 19c or 23ai.
  They depend on the **EM release** (13.5 vs 24ai), which the operator's environment
  pins. No DB-version branching is needed in the emcli/emctl wrappers.
- **The SYSMAN MGMT$ public views** read by `sql/*.sql` (`MGMT$TARGET`, `MGMT$TARGETS`,
  `MGMT$BLACKOUTS`, `MGMT$TEMPLATES`, `MGMT$AVAILABILITY`, `MGMT$ALERT_CURRENT`,
  `GC$LOADER_QSTATS`) are part of the EM repository schema and are present on both 19c
  and 23ai repositories at a given EM release. The SQL degrades gracefully (prints a
  NOTE, never errors) when SYSMAN is not visible from `dba_ai_conn`.
- **`V$`/`DBA_*` objects** used for the DB-side report (`V$DATABASE`, `V$INSTANCE`,
  `V$SYSAUX_OCCUPANTS`, `DBA_DATA_FILES`, `DBA_FREE_SPACE`, `DBA_SCHEDULER_JOBS`,
  `DBA_TAB_STATISTICS`, `DBA_OBJECTS`, `PRODUCT_COMPONENT_VERSION`) and
  `FETCH FIRST n ROWS ONLY` row-limiting are present and behave identically on 19c and
  23ai. No deprecated/removed views are referenced.
- **non-CDB is desupported in 23ai.** The skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. A 19c non-CDB repository must become
  a CDB/PDB before/while moving to 23ai (see the upgrade runbook).
- **EM is separately versioned from the DB.** The OEM/Cloud Control *product* upgrade
  (runbook `#oem-upgrade`) tracks the EM release (13.5 -> 24ai); the *repository DB*
  upgrade (runbook `#repo-db-upgrade`) tracks the DB release (19c -> 23ai). They are
  sequenced, not the same operation.

## emcli / emctl tooling (target, blackout, template, repository wrappers)

| Aspect | 19c repository | 23ai repository | Handling in this skill |
|--------|----------------|-----------------|------------------------|
| `emcli get_targets / add_target / delete_target / relocate_targets / resyncAgent` | EM-driven (13.5) | EM-driven (24ai) | Same verbs/args in `manage_targets.{sh,ps1}`; no branch. |
| `emcli get_blackouts / create_blackout / stop_blackout` | EM-driven | EM-driven | Same in `manage_blackout.{sh,ps1}`; `-schedule="duration:-1"` = indefinite on both. |
| `emcli list_templates / create_template / apply_template / delete_template / export_template` | EM-driven | EM-driven | Same in `manage_template.{sh,ps1}`; `-input_file=template:<xml>`, `-copy_mode` honoured on both. |
| `emctl status oms -details`, `emctl config oms -list_repos_details`, `emctl exportconfig/importconfig oms` | EM-driven | EM-driven | Read-only `status` path in `repository_admin.{sh,ps1}`; export/import live in the runbook. |
| emcli session auth (wallet / `emcli login` out-of-band) | Supported | Supported | All wrappers require a pre-established session; never accept creds on argv. |
| emcli verb-name drift across EM patch levels (e.g. `resyncAgent` vs `resync_agent`, `list_templates` vs `describe_template`) | Possible within 13.5.x | Possible within 24ai | Wrappers use the mainstream verb and probe for existence tolerantly; if a verb name differs on your EM RU, the dry-run plan shows the exact command for the operator to adjust. |

## SYSMAN repository schema & in-DB administration

Scope: `sql/repository_health.sql`, `sql/repository_dictionary.sql`, and the in-DB parts
of `repository_admin.{sh,ps1}` (status probe, SYSMAN stats gather, pause/resume of
SYSMAN scheduler jobs). All run on a 19c or 23ai repository DB.

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `SYSMAN.MGMT$*` public views (TARGET, TARGETS, BLACKOUTS, TEMPLATES, AVAILABILITY, ALERT_CURRENT) | Present (EM repo schema) | Present | Same read-only queries; wrapped so a non-SYSMAN connection prints a NOTE and continues. |
| `SYSMAN.GC$LOADER_QSTATS` (loader/receiver backlog) | Present | Present | `repository_health.sql` reads it best-effort (`KEYVAL repo_loader_backlog`). |
| `SYSMAN.gather_stats` supported repository stats proc | Available | Available | `repository_admin gather-stats` calls it first; falls back to `DBMS_STATS.GATHER_SCHEMA_STATS('SYSMAN')`. Both restorable. |
| `DBMS_STATS.RESTORE_SCHEMA_STATS` / optimizer-stats history | Available (default 31-day history) | Available | This is the documented rollback for `gather-stats`. |
| `DBMS_SCHEDULER.DISABLE/ENABLE` on SYSMAN jobs (pause/resume collection) | Supported | Supported | Same calls; `force=>TRUE` on DISABLE; idempotent via enabled-count probe. |
| `DBA_SCHEDULER_JOBS.enabled` ('TRUE'/'FALSE') | Present | Present | Drives pause/resume idempotency + postcheck. |
| `PRODUCT_COMPONENT_VERSION` columns | `version` + `version_full` | `version_full` (and `version`) | Upgrade runbook reads `version_full` (present on both) for the repo DB release. |
| `V$SYSAUX_OCCUPANTS` (OEM repo lives in SYSAUX) | Present | Present | Same SYSAUX headroom report. |
| non-CDB repository | Allowed on 19c | **Desupported** — repository must be CDB/PDB | Skill targets the connected container; a 19c non-CDB repo must be converted before 23ai (runbook `#repo-db-upgrade`). |
| `RepManager` (drop/create repository) location/args | `$OMS_HOME/sysman/admin/emdrep/bin/RepManager` | Same path; EM-version-driven args | TIER-3 only (runbook `#repo-destructive`); never scripted. |

## OEM / Cloud Control product upgrade (Tier-3 runbook deltas)

Scope: deltas the operator should know when following `references/runbooks.md`
(`#oem-upgrade`, `#repo-db-upgrade`, `#oem-dr`, `#repo-destructive`). Plan-only/human-driven.

| Aspect | Cloud Control 13.5 (19c repo) | EM 24ai (23ai repo) | Note for the runbook |
|--------|-------------------------------|---------------------|----------------------|
| Product name / installer | "Enterprise Manager Cloud Control 13.5.x" | "Enterprise Manager 24ai" (Cloud Control rename) | Same upgrade *workflow* ("upgrade an existing EM system"); installer binary + bundled JDK differ. |
| Certification matrix strictness | Looser; broad 19c repo certification | Tighter; enforces newer DB/OS/JDK floors at prereq | Run the installer `-prereqCheck` pass first; resolve the DB/JDK floor before Step 3. |
| Repository DB floor | 19c (and some 12.2/18c historically) | 23ai (per the 24ai certification matrix) | If repo DB is below the floor, do `#repo-db-upgrade` FIRST. |
| Repository schema upgrade mechanism | Installer-driven SYSMAN DDL/PLSQL | Same model, installer-driven | Never hand-run repository upgrade SQL on either; let the installer drive it. |
| OMS control verbs (`emctl stop/start oms -all`, `status oms -details`) | Supported | Supported | Identical operator commands; new `<OMS_HOME>/bin/emctl` after upgrade. |
| `emctl exportconfig/importconfig oms` for DR | Supported | Supported | DR runbook (`#oem-dr`) uses both on either release. |
| Multi-OMS upgrade order | First OMS (does repo), then additional OMSes | Same | Behaviour unchanged; SLB fronts the OMSes. |
| Agent compatibility post-upgrade | Older agents keep working; upgrade on a plan | Same | Plan agent upgrades after the OMS upgrade (Setup -> Upgrade Agents). |
| 19c->23ai repo DB upgrade tool | AutoUpgrade / DBUA (patching-and-upgrades skill) | AutoUpgrade / DBUA | EM only quiesces/repoints; the DB upgrade itself is delegated, not improvised here. |

## Deprecations / desupport relevant to OEM tooling (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** A 19c non-CDB repository must be a
  CDB/PDB for a 23ai repository; EM must certify the CDB/PDB topology. Flagged in
  `#repo-db-upgrade`.
- **Traditional `exp`/`imp`** are not used by this skill (template export is EM's own
  `export_template` XML, not Data Pump).
- No deprecated `V$`/`DBA_*`/`ALL_*` views or removed parameters from the 19c->23ai jump
  are used by the SQL or wrappers; all referenced objects exist on both releases.
- EM verb-name drift is an **EM-release** concern, not a DB-release concern; the
  wrappers print the exact emcli/emctl plan in dry-run so the operator can adapt to an
  unusual EM RU.

## General

- All `V$` / `DBA_*` objects, the `SYSMAN.MGMT$*` public views, and `FETCH FIRST n ROWS
  ONLY` row-limiting used here are present and behave identically on both 19c and 23ai
  repositories at a given EM release.
- emcli/emctl behaviour is pinned by the **EM release** (13.5 vs 24ai), which the
  operator's environment controls; the DB-version axis does not change those verbs.
- Any future per-version branch should be added to the relevant wrapper and noted here,
  per `_common/references/conventions.md` section 11.
