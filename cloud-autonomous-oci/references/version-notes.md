# Cloud / Autonomous (OCI) - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
that matter to the cloud / Autonomous (OCI) skill - Autonomous DB monitoring & patching,
Autonomous DB and Base Database provisioning, cloud-managed backup configuration,
auto-scaling, OCI IAM / DB-access policy, and the Tier-3 ExaCC / cloud-migration runbooks.
All SQL and OCI-CLI in this skill is written to run for BOTH releases on the relevant OCI
shape; where behaviour differs the wrapper either branches or the operator follows the
per-version note below. Per `_common/references/conventions.md` section 11, record any new
per-version branch here.

## At-a-glance summary

- **The OCI control plane is version-neutral.** Every `oci db ...` / `oci iam ...`
  command in this skill (provision, update backup retention, toggle auto-scaling, manage
  IAM policy, ExaCC scale/patch, ZDM/DMS) takes the Oracle release as a **parameter**
  (`--db-version 19c|23ai` for ADB, `19.0.0.0|23.0.0.0` for Base/ExaCC); the CLI verb and
  flags do not change between releases.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; in-DB SQL targets
  whatever container `dba_ai_conn` selects (CDB root or PDB). On ADB you always operate
  inside a PDB-like container as the `ADMIN` user.
- **Autonomous Database auto-patches on both releases.** `check_patch_status.*` only
  OBSERVES; the maintenance-run cadence and the in-DB inventory views are the same shape on
  19c and 23ai ADB.
- **23ai adds new datatypes** (native `BOOLEAN`, native `JSON`, `VECTOR`) - relevant to
  migration: a 23ai source using them cannot be Data Pump-loaded into a 19c target (Data
  Pump is forward-compatible only). Flagged in the ZDM runbook.
- **The monitoring/inventory views used here exist and behave identically** on 19c and
  23ai (and on the Autonomous profile, where some `V$` are restricted - the SQL degrades to
  NULL rather than failing).

(Detailed per-family notes follow.)

## Autonomous DB monitoring (`check_adb_health.*` + `sql/autonomous_db_monitoring.sql`)

| Aspect | 19c (ADB) | 23ai (ADB) | Handling in this skill |
|--------|-----------|------------|------------------------|
| `V$DATABASE` (open_mode, database_role), `GV$SESSION`, `V$SYSMETRIC`, `V$SERVICEMETRIC` | Present | Present | Same query; `WHENEVER SQLERROR CONTINUE` so a restricted view degrades to NULL on Serverless. |
| `SYS_CONTEXT('USERENV', ...)` for DB_NAME/CON_NAME/SERVICE_NAME | Supported | Supported | Identity block identical. |
| `DBA_DATA_FILES` / `DBA_FREE_SPACE` storage view | Present | Present | Storage section identical (ADB storage is auto-managed; we watch growth). |
| `product_component_version.version_full` | Present | Present | `db_version` KEYVAL identical. |
| ADB consumer groups / service metrics (`group_id=10`) | Present | Present | Same `V$SERVICEMETRIC` slice. |
| OCI control-plane `oci db autonomous-database get` shape (lifecycle-state, compute-count, auto-scaling flags) | Same JSON | Same JSON | `--query` paths identical; release is just a field. |

## Autonomous DB & Base Database provisioning (`provision_autonomous_db.*`, `provision_base_db.*`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| ADB `--db-version` | `19c` | `23ai` | Default `23ai`; override via `--db-version`/`-DbVersion` or `ODB_ADB_DBVERSION`. CLI verb unchanged. |
| Base/ExaCC `--db-version` string | `19.0.0.0` | `23.0.0.0` | Default `19.0.0.0`; confirm exact available build with `oci db version list`. Verb unchanged. |
| ADB compute model | ECPU (OCPU legacy) | ECPU | Both wrappers use the **ECPU** model (`--compute-model ECPU`, `--compute-count`); OCPU is legacy and not used. |
| ADMIN/SYS password source | OCI Vault secret (`--admin-password-secret-id`) | Same | Identical on both; never a literal. Refused in `--execute` if the Vault secret OCID is unset (EX_SECRET). |
| Workload types (OLTP/ATP, DW/ADW, AJD, APEX) | All available | All available | `--workload`/`-Workload` passes through unchanged. |
| 23ai-only features at create (e.g. some AI/VECTOR options) | n/a | Available on 23ai ADB | Not set by these wrappers (keep create minimal/portable); enable post-create per feature skill. |

## Cloud backup configuration (`configure_cloud_backup.*`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| ADB automatic-backup retention (`--backup-retention-period-in-days`) | Supported | Supported | Same flag; idempotent diff of `backup-retention-period-in-days`. |
| ADB long-term backups (`create-backup --is-long-term-backup`) | Supported | Supported | Referenced in the terminate escape hatch (final backup); same on both. |
| Base DB managed auto-backup config (`db-backup-config` JSON: autoBackupEnabled, recoveryWindowInDays) | Supported | Supported | Same JSON shape; idempotent diff of `recovery-window-in-days`. |
| On-prem RMAN / scheduled-backup wrappers | n/a here | n/a here | Owned by the **backup-and-recovery skill**; this skill is cloud-managed backup only. |

## Auto-scaling configuration (`configure_autoscaling.*`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| ADB compute auto-scaling (`--is-auto-scaling-enabled`, ECPU burst to 3x) | Supported | Supported | Same flag; idempotent diff of `is-auto-scaling-enabled`. |
| ADB storage auto-scaling (`--is-auto-scaling-for-storage-enabled`, grow to 3x) | Supported | Supported | Optional `--storage`; left unchanged when omitted. |
| Online / reversible toggle | Yes | Yes | Online on both; reversible (toggle back). T2 dry-run default applies. |

## OCI IAM / DB-access policy (`manage_iam_policy.*`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| OCI IAM policy create/update/list/get | Version-neutral | Version-neutral | Pure OCI IAM; independent of the Oracle DB release. Policy text governs who may manage/operate DB resources, Vault secrets, backups. |
| Policy-as-code idempotency (normalised statement diff) | n/a | n/a | Same on both; jq-or-fallback normalisation. Delete is T3 (`#iam-policy-remove`). |
| Centrally Managed Users / EUS / IAM-DB integration | Different feature family | Different feature family | NOT in this skill - those belong to the **security / access-management skill**; this skill manages the **OCI IAM** policy layer only. |

## Tier-3 runbooks (ExaCC + cloud migration)

Scope: deltas the operator should know when following `references/runbooks.md`
(`#exacc`, `#zdm`, `#iam-policy-remove`, `#terminate-resource`). Plan-only/human-driven.

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| ExaCC VM-cluster scale (`cloud-vm-cluster update --cpu-core-count/--storage-size-in-gbs`) | Same CLI | Same CLI | Release-agnostic; storage scale-UP is one-way on both. |
| ExaCC quarterly RU via maintenance-runs (rolling) | RU target = 19.x | RU target = 23.x | Same maintenance-run flow; patch OCID differs by release. Datapatch applied by automation. |
| `db database create` on ExaCC (`--db-version`) | `19.0.0.0` | `23.0.0.0` | Verb unchanged; version string differs. Password from Vault on both. |
| ZDM `zdmcli migrate database` (physical, Data Guard) | Supported | Supported | Same workflow; target release set in the response file. Cross-endian requires the logical path. |
| ZDM/DMS logical (Data Pump +/- GoldenGate) - ADB targets | Supported | Supported | Required for ADB and cross-version. **Data Pump is forward-compatible only**: a 23ai dump using native BOOLEAN/JSON/VECTOR will NOT import into 19c unless those objects are excluded / `VERSION=` is set. |
| DMS `oci database-migration ...` with Vault-backed connections | Supported | Supported | Connection credentials from `--password-secret-id` (Vault) on both. |
| 19c -> 23ai in-flight or post-move upgrade | source 19c | target 23ai | Migration moves the data; the version JUMP (19c->23ai) is an **AutoUpgrade/patching-skill** task - cross-reference, do not improvise here. |

## Deprecations / desupport relevant to cloud / Autonomous (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All in-DB SQL here targets the container
  `dba_ai_conn` selects; ADB is inherently container-based.
- **OCPU compute model**: legacy on ADB; this skill uses the **ECPU** model exclusively.
- **Traditional `exp`/`imp`**: long deprecated; migrations here use **Data Pump / ZDM /
  DMS** only.
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c->23ai jump are used
  by this skill; all monitoring/inventory queries target objects present in both (and on
  the Autonomous profile, restricted views degrade to NULL rather than erroring).

## General

- All `V$` / `GV$` / `DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here
  are present and behave identically on 19c and 23ai (and on ADB Serverless/Dedicated,
  with the documented graceful-degradation on restricted views).
- The OCI CLI is the integration surface for every host-side cloud op (it cannot run
  through SQLcl MCP - restriction level 4 - so these are `.sh`/`.ps1` "script" mechanisms,
  later to front a guarded `oracle-dba-ops` MCP). The CLI is release-neutral; the Oracle
  version is always a parameter, never a different command.
- Any future per-version branch should be added to the relevant wrapper and noted here, per
  `_common/references/conventions.md` section 11.
