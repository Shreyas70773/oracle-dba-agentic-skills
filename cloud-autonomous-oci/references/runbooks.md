# Oracle DBA - Cloud / Autonomous (OCI): TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (STRUCTURAL / MIGRATION / HA / DESTRUCTIVE).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these end-to-end. By design.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not provision, migrate, scale, or delete anything.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  explicitly says `AS SYSDBA`** (and then only supplied **interactively** by the
  operator — never the default, never auto). On Autonomous DB you connect as the
  `ADMIN` user (or a least-privilege DBA user) via the downloaded wallet; there is no
  SYSDBA on ADB Serverless.
- **OCI control-plane** work uses the **OCI CLI** authenticated by the host's
  `~/.oci/config` **or** an **instance principal** (`OCI_CLI_AUTH=instance_principal`).
  **Never** put API keys, passphrases, or DB passwords on the command line. DB
  passwords for create/restore resolve from an **OCI Vault secret** (`--admin-password-secret-id`),
  not literals.
- **ZDM (Zero Downtime Migration)** authenticates source/target with **SSH keys** and
  reads DB credentials from a **response file that references a wallet / Vault**, never
  inline plaintext. ExaCC/ExaDB-C control-plane actions use the OCI CLI as above.
- **Secrets**: Oracle Wallet / OCI Vault / external password store only. No plaintext in
  argv, env, files, or these runbooks. Placeholders like `<ADB_OCID>` are values you
  substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each significant
  event with `log_event cloud-oci <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/cloud-oci/cloud-oci.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/cloud-oci/cloud-oci.log`
- **Approval gate (every section)**. Before any structural/migration step, the operator
  must pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token cloud-oci <task-id> \
    ".claude/skills/oracle-dba/cloud-autonomous-oci/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill cloud-oci -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/cloud-autonomous-oci/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, on OCI cloud
  shapes. Per-version deltas are called out inline and summarised in
  `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance/downtime window confirmed; stakeholders + app owners notified.
2. [ ] **Right tenancy / region / compartment**: `oci iam region list`; confirm
       `OCI_CLI_PROFILE` / `~/.oci/config` points at the intended tenancy. Migrating or
       scaling the **wrong** environment is the classic cloud catastrophe.
3. [ ] **OCID inventory recorded**: source DB OCID, target DB-system/VM-cluster/ExaInfra
       OCID, compartment OCID, subnet OCID(s), Vault secret OCID(s). Write them down.
4. [ ] **Backups / fallback verified**: a current, **restorable** backup exists for the
       source (cloud-managed auto-backup or a manual long-term backup) so you can roll
       back. For migrations, the source remains intact until cutover.
5. [ ] **Quotas / limits / capacity** checked in the target compartment (ECPU, storage,
       VM-cluster headroom). `oci limits resource-availability get ...`.
6. [ ] **Network path proven**: source <-> target connectivity (FastConnect/VPN/peering),
       listener/port reachability, and DNS. For ZDM, SSH from the ZDM host to BOTH source
       and target works key-based.
7. [ ] **Data Guard / replica awareness**: if a standby or read replica exists, decide how
       it is handled during the operation; do not diverge configurations.
8. [ ] **Multitenant scope**: 19c+ is CDB-by-default; **23ai is CDB-only (non-CDB
       desupported)**. Identify CDB vs PDB scope for the operation.
9. [ ] **Rollback/abort plan open** in front of you (each section has one). Know your
       point of no return (e.g. ZDM SWITCHOVER, ExaCC scale-down of the last node).

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Exadata Cloud@Customer (ExaCC) management | [`#exacc`](#exacc) | VM cluster / DB-system / scaling / patching on ExaCC + ExaDB-C |
| 2 | Cloud migration (ZDM / DMS) | [`#zdm`](#zdm) | Zero Downtime Migration + Database Migration Service to OCI |
| A1 | IAM policy removal (escape hatch) | [`#iam-policy-remove`](#iam-policy-remove) | delete an IAM policy that `manage_iam_policy` refuses |
| A2 | Terminate / scale-down a DB resource (escape hatch) | [`#terminate-resource`](#terminate-resource) | terminate ADB / Base DB / VM cluster |

---

<a id="exacc"></a>
## 1. Exadata Cloud@Customer (ExaCC) management — TIER 3

**Anchor:** `#exacc` · **task-id:** `exacc-manage`

### When it applies
Lifecycle and capacity operations on **Exadata Cloud@Customer (ExaCC)** or **Exadata
Database Service on Dedicated Infrastructure (ExaDB-C@C / ExaDB-D)**: creating/scaling a
**VM cluster**, scaling **ECPU/OCPU** or **storage**, applying **Grid Infrastructure / DB
RU** through the cloud automation, and adding/removing DB homes. These touch shared,
customer-resident Exadata infrastructure — multiple databases and tenants can be affected,
so they are **never** auto-executed.

> ExaCC = Oracle-managed Exadata hardware in **your** data centre, controlled through the
> OCI control plane. You manage **VM clusters, DB systems, databases, and DB homes**; the
> **Exadata Infrastructure** and **cell/switch** layers are Oracle-operated (you request,
> you do not patch cells directly). Smart Scan / IORM / cell tuning is the **Exadata
> skill's** domain — cross-reference it.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket. Gate: `require_approval_token cloud-oci exacc-manage ...#exacc`.
- [ ] Confirm **which layer** you are changing: Exadata Infrastructure (Oracle-scheduled
      maintenance) vs **VM cluster / DB system** (you drive). You only drive the latter.
- [ ] **Capacity headroom** on the Exadata Infrastructure for the scale-up
      (`oci db cloud-exadata-infrastructure get`); ECPU/storage available.
- [ ] **Maintenance window** agreed for any rolling GI/DB patch; co-tenants on the same
      infra notified if a quarterly maintenance run is being scheduled.
- [ ] **All databases on the target VM cluster** have current backups; note their OCIDs.
- [ ] For node add/remove: RAC awareness — services relocate; confirm Application
      Continuity / TAF so sessions survive (cross-ref the RAC/HA skill).

### Assess (read-only, safe — run first)
```bash
# Identify the Exadata Infrastructure, VM clusters, and DB systems (read-only):
oci db cloud-exadata-infrastructure list --compartment-id <COMPARTMENT_OCID> --all
oci db cloud-exadata-infrastructure get  --cloud-exa-infra-id <EXAINFRA_OCID>
oci db cloud-vm-cluster list --compartment-id <COMPARTMENT_OCID> --all
oci db cloud-vm-cluster get  --cloud-vm-cluster-id <VMCLUSTER_OCID> \
  --query 'data.{state:"lifecycle-state",ocpu:"cpu-core-count",ecpu:"compute-model",storage:"storage-size-in-gbs",nodes:"node-count"}'
# Databases / DB homes on the cluster:
oci db database list --compartment-id <COMPARTMENT_OCID> --vm-cluster-id <VMCLUSTER_OCID> --all
oci db db-home   list --compartment-id <COMPARTMENT_OCID> --vm-cluster-id <VMCLUSTER_OCID> --all
# Pending/last cloud maintenance:
oci db maintenance-run list --compartment-id <COMPARTMENT_OCID> --target-resource-id <VMCLUSTER_OCID> --all
```
```sql
-- In-DB (dba_ai_conn) read-only sanity on a database that lives on the cluster:
SELECT instance_name, host_name, status, version_full FROM v$instance, product_component_version WHERE ROWNUM=1;  -- 19c & 23ai
SELECT name, open_mode, database_role FROM v$database;
```

### Execution — choose the branch you need (STRUCTURAL — token required)

**1A. Scale a VM cluster's ECPU/OCPU (online, reversible).**
> Scaling cores up/down on ExaCC is online on the VM cluster. Reversible (scale back).
```bash
# ECPU model (preferred on current ExaCC):
oci db cloud-vm-cluster update --cloud-vm-cluster-id <VMCLUSTER_OCID> \
  --cpu-core-count <NEW_CORES> --wait-for-state AVAILABLE
# Verify:
oci db cloud-vm-cluster get --cloud-vm-cluster-id <VMCLUSTER_OCID> --query 'data."cpu-core-count"'
```

**1B. Scale storage (grow only — NOT shrinkable; one-way).**
```bash
oci db cloud-vm-cluster update --cloud-vm-cluster-id <VMCLUSTER_OCID> \
  --storage-size-in-gbs <NEW_GB> --wait-for-state AVAILABLE
```
> **Point of no return:** storage scale-UP cannot be reversed (ASM diskgroups grow). Size
> deliberately.

**1C. Create a new database / DB home on the cluster (additive, reversible).**
> Password comes from an OCI Vault secret — never a literal. 19c uses `--db-version
> 19.0.0.0`; 23ai uses `23.0.0.0` (confirm exact available version with
> `oci db version list --compartment-id <C> --db-system-shape <SHAPE>`).
```bash
oci db database create \
  --db-home-id <NEW_OR_EXISTING_DBHOME_OCID> \
  --db-name <DBNAME> \
  --admin-password-secret-id <VAULT_SECRET_OCID> \
  --pdb-name <PDBNAME> \
  --wait-for-state AVAILABLE
```

**1D. Apply a quarterly GI/DB RU via cloud automation (rolling; maintenance window).**
> ExaCC patching is driven through **maintenance runs**, applied **rolling** across nodes
> by the cloud automation — you do NOT run `opatchauto` by hand on ExaCC. Same flow on 19c
> and 23ai; the RU target differs by release.
```bash
# List the patch targets / pending maintenance, then update the schedule or trigger:
oci db maintenance-run list --compartment-id <COMPARTMENT_OCID> --target-resource-id <VMCLUSTER_OCID> --all
oci db maintenance-run update --maintenance-run-id <MAINT_RUN_OCID> \
  --is-enabled true --patching-mode ROLLING --wait-for-state SUCCEEDED
# Or apply a specific DB-home patch (rolling):
oci db db-home list --compartment-id <COMPARTMENT_OCID> --vm-cluster-id <VMCLUSTER_OCID> --all
oci db db-home update --db-home-id <DBHOME_OCID> --patch-id <PATCH_OCID> --patch-action APPLY --wait-for-state AVAILABLE
```
> After a DB-home patch, **datapatch** is applied by the automation; verify with the
> in-DB checks below. (For deep RU/patch mechanics see the **patching skill**; for
> standby-first patching see the **HA/Data Guard skill**.)

**1E. Add / remove a VM-cluster node (RAC topology change — disruptive to services).**
> Cross-reference the **RAC/HA skill** for node add/delete RCA and service relocation.
> Adding is additive; **removing the last viable node is destructive** to the cluster.
```bash
# Node count is changed via the VM cluster update (where supported on your ExaCC gen):
oci db cloud-vm-cluster update --cloud-vm-cluster-id <VMCLUSTER_OCID> \
  --cpu-core-count <CORES> --wait-for-state AVAILABLE   # capacity reshaped across nodes
```

### Verification
```bash
oci db cloud-vm-cluster get --cloud-vm-cluster-id <VMCLUSTER_OCID> \
  --query 'data.{state:"lifecycle-state",cores:"cpu-core-count",storage:"storage-size-in-gbs"}'   # expect AVAILABLE + new shape
oci db maintenance-run get --maintenance-run-id <MAINT_RUN_OCID> --query 'data."lifecycle-state"' # SUCCEEDED for a patch
```
```sql
-- In-DB post-patch / post-scale health (dba_ai_conn read-only):
SELECT comp_id, status FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');           -- expect no rows
SELECT action, status FROM dba_registry_sqlpatch ORDER BY action_time DESC FETCH FIRST 5 ROWS ONLY;  -- last patch SUCCESS
SELECT COUNT(*) AS invalid_objects FROM dba_objects WHERE status='INVALID';                    -- watch for spikes
SELECT inst_id, instance_name, status FROM gv$instance;                                        -- all OPEN (RAC)
```
- [ ] All databases on the cluster OPEN and serviceable; services registered with SCAN.
- [ ] `log_event cloud-oci exacc-manage T3 false ok action=<scale|patch|create> ...`.

### Rollback / abort guidance
- **Core scaling (1A)** is reversible — scale back to the prior `--cpu-core-count`.
- **Storage scale-up (1B)** is **NOT reversible** — there is no shrink. If oversized, the
  only remedy is rebuild/migrate; do not over-provision.
- **Patch (1D)**: cloud-driven RUs apply rolling; if a node fails to patch, the automation
  stops — do **not** hand-patch around it. Open an Oracle SR with the maintenance-run ID,
  and (if needed) follow the **patching skill** rollback (`datapatch -rollback` is
  Oracle-coordinated on ExaCC). A guaranteed restore point taken pre-patch (T2 in the
  backup skill) lets you flash back a single DB if the RU is bad.
- **Database create (1C)** is additive — terminate the new DB (`#terminate-resource`) to
  back out; existing DBs untouched.
- **Node remove**: never remove the last healthy node. If a node eviction/split-brain
  occurs, that is **clusterware RCA** — escalate to the RAC/HA skill, do not improvise.

---

<a id="zdm"></a>
## 2. Cloud migration (ZDM / DMS) — TIER 3

**Anchor:** `#zdm` · **task-id:** `cloud-migrate`

### When it applies
Migrate an on-prem (or other-cloud) Oracle database **into OCI** — to a Base Database VM,
ExaCC/ExaDB-D, or Autonomous Database — using **Zero Downtime Migration (ZDM)** or the
**OCI Database Migration Service (DMS)**. ZDM is the workhorse for physical (Data
Guard-based, near-zero-downtime) and logical (Data Pump / GoldenGate) migrations; DMS is
the managed-service front-end (often used for **ADB** targets and logical moves).

> **Pick the method by target + downtime tolerance:**
> - **Physical (ZDM, Data Guard)** — same endianness, near-zero downtime, target is Base
>   DB/ExaCC/ExaDB-D (NOT ADB). Source becomes a standby, then you switch over.
> - **Logical (ZDM/DMS, Data Pump +/- GoldenGate)** — required for **ADB** targets,
>   cross-version consolidation, cross-endian, or schema-subset moves. Downtime = the
>   Data Pump window unless GoldenGate keeps the gap.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket. Gate: `require_approval_token cloud-oci cloud-migrate ...#zdm`.
- [ ] **Method chosen** (physical vs logical) and **target shape** (Base/ExaCC/ADB) fixed.
- [ ] **ZDM host** provisioned (separate VM), ZDM software installed, and **key-based SSH**
      proven from the ZDM host to **both** source and target. `zdmcli -build` shows version.
- [ ] **Endianness** confirmed equal for physical migration (cross-endian -> logical only):
      `SELECT platform_name, endian_format FROM v$transportable_platform;` on both ends.
- [ ] **Versions/compat**: target `COMPATIBLE` >= source; for ADB/logical, 23ai-only
      datatypes (native BOOLEAN/JSON/VECTOR) are not loadable into 19c (Data Pump is
      forward-compatible only). For 19c->23ai upgrades plan the in-flight upgrade or
      post-move `AutoUpgrade` (patching/upgrade skill).
- [ ] **Connectivity & TDE**: target requires TDE on cloud (Base DB/ExaCC keystore ready;
      ADB is encrypted by default). Wallets/keystores staged via **Vault**, never plaintext.
- [ ] **Response file** prepared referencing wallet/Vault for credentials (NO inline
      passwords). Backups of source verified (rollback = keep source primary).

### Assess (read-only, safe)
```bash
# ZDM: evaluate (dry-run) a migration job WITHOUT moving data:
zdmcli migrate database \
  -sourcedb <SRC_DB_UNIQUE_NAME> \
  -sourcenode <SRC_HOST> -srcauth zdmauth -srcarg1 user:<os_user> -srcarg2 identity_file:<ssh_key> \
  -targetnode <TGT_HOST> -tgtauth zdmauth -tgtarg1 user:<os_user> -tgtarg2 identity_file:<ssh_key> \
  -rsp <response_file>.rsp \
  -eval                                   # EVAL = read-only feasibility; changes nothing
zdmcli query job -jobid <JOB_ID>          # watch the eval result
```
```sql
-- In-DB readiness (dba_ai_conn read-only, on SOURCE):
SELECT platform_name, endian_format FROM v$transportable_platform
 WHERE platform_name = (SELECT platform_name FROM v$database);                 -- 19c & 23ai
SELECT property_name, property_value FROM database_properties WHERE property_name LIKE '%NLS%';
SELECT comp_id, status FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');  -- clean source
```

### Execution — physical (ZDM, Data Guard-based; near-zero downtime) (token required)
> 19c and 23ai: the `zdmcli` workflow is the same; the target DB version is set in the
> response file. The flow is: ZDM stands up the OCI target as a **standby**, syncs via
> Data Guard, then **switches over** at your cutover.
```bash
# 1) Start the migration (online sync phase begins; source stays PRIMARY and serving):
zdmcli migrate database \
  -sourcedb <SRC_DB_UNIQUE_NAME> \
  -sourcenode <SRC_HOST> -srcauth zdmauth -srcarg1 user:<os_user> -srcarg2 identity_file:<ssh_key> \
  -targetnode <TGT_HOST> -tgtauth zdmauth -tgtarg1 user:<os_user> -tgtarg2 identity_file:<ssh_key> \
  -rsp <response_file>.rsp \
  -pauseafter ZDM_CONFIGURE_DG_SRC        # pause BEFORE switchover so you control cutover

zdmcli query job -jobid <JOB_ID>          # monitor to the pause point; confirm DG apply caught up

# 2) Cutover when lag is ~0 and stakeholders are ready (POINT OF NO RETURN):
zdmcli resume job -jobid <JOB_ID>         # performs the Data Guard SWITCHOVER to OCI target
zdmcli query  job -jobid <JOB_ID>         # to COMPLETED
```

### Execution — logical (ZDM/DMS, Data Pump +/- GoldenGate; ADB or cross-platform) (token required)
> Required for **ADB targets** and cross-endian/consolidation. ZDM logical orchestrates
> Data Pump (export -> Object Storage -> import) and can layer GoldenGate to keep the gap.
```bash
# ZDM logical (offline = downtime is the Data Pump window):
zdmcli migrate database -rsp <logical_response_file>.rsp \
  -sourcenode <SRC_HOST> -srcauth zdmauth -srcarg1 user:<os_user> -srcarg2 identity_file:<ssh_key> \
  -targetnode <TGT_HOST> -tgtauth zdmauth -tgtarg1 user:<os_user> -tgtarg2 identity_file:<ssh_key> \
  -dataonly false
zdmcli query job -jobid <JOB_ID>
```
```bash
# OR OCI Database Migration Service (managed; common for ADB):
oci database-migration migration create \
  --compartment-id <COMPARTMENT_OCID> --type ONLINE \
  --source-database-connection-id <SRC_CONN_OCID> \
  --target-database-connection-id <TGT_CONN_OCID> \
  --display-name <MIGRATION_NAME> --wait-for-state ACTIVE
oci database-migration migration start --migration-id <MIGRATION_OCID> --wait-for-state SUCCEEDED
oci database-migration job list --migration-id <MIGRATION_OCID> --all   # watch progress
```
> Connections (`source/target-database-connection-id`) store credentials in **Vault** —
> create them with `oci database-migration connection create ... --password-secret-id <VAULT_OCID>`.

### Verification (post-cutover, on the OCI TARGET)
```sql
-- dba_ai_conn against the migrated OCI DB:
SELECT name, open_mode, database_role FROM v$database;                 -- READ WRITE, PRIMARY
SELECT comp_id, status FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');  -- no rows
SELECT COUNT(*) FROM dba_objects WHERE status='INVALID';               -- compare to source baseline
-- Row-count / checksum spot-check on critical schemas:
SELECT owner, COUNT(*) FROM dba_tables WHERE owner IN ('<APP_SCHEMA>') GROUP BY owner;
```
```bash
# Physical: confirm the old primary is now standby (or decommissioned per plan):
dgmgrl /  "SHOW CONFIGURATION;"          # OS/wallet auth; never plaintext
# DMS: job state SUCCEEDED:
oci database-migration migration get --migration-id <MIGRATION_OCID> --query 'data."lifecycle-state"'
```
- [ ] Application connect string repointed to the OCI target; smoke tests pass.
- [ ] `log_event cloud-oci cloud-migrate T3 false ok method=<physical|logical> ...`;
      `emit_metric cloud-oci cloud-migrate T3 false cutover_minutes <n>`.

### Rollback / abort guidance
- **Before cutover** (physical) the **source is still PRIMARY and serving** — abort any
  time: `zdmcli abort job -jobid <JOB_ID>` and tear down the half-built OCI standby. No
  data loss; you simply did not switch over.
- **Logical, before the final import/cutover**: the source is untouched (export reads
  only). Discard the OCI target and retry; nothing on the source changes until you
  repoint the application.
- **After cutover** (the point of no return): to revert you must **switch back** (Data
  Guard switchover the other way if the old primary was kept as standby) or restore the
  source from its pre-migration backup and replay any post-cutover changes. This is why
  pre-flight step 4 (verified source backup) is mandatory and why you should keep the old
  primary as a standby for a defined fallback window before decommissioning it
  (decommission belongs to the lifecycle skill).
- If ZDM/DMS errors mid-phase: **do not** hand-edit Data Guard or the target — query the
  job (`zdmcli query job` / `oci database-migration job list`), fix the reported cause
  (SSH, space, TDE keystore, connectivity), and **resume**. Forcing past an error risks a
  diverged/corrupt target.

---

# Appendix: TIER-3 escape hatches (refused by the T2 scripts)

> The day-to-day cloud config work (provisioning, backup-retention, auto-scaling, IAM
> policy create/update) is T1/T2 and lives in `scripts/` (auto-executable at T2 with
> `--dry-run` default). The sections below are the **T3 escape hatches** that those T2
> scripts deliberately REFUSE to perform automatically (they print this runbook and exit
> `EX_APPROVAL`=6 instead). Same rules: human operator, approval token, wallet/Vault-only
> secrets.

<a id="iam-policy-remove"></a>
## A1. IAM policy removal — TIER 3 (STRUCTURAL / DESTRUCTIVE)

**Anchor:** `#iam-policy-remove` · **task-id:** `manage-iam-policy` (delete escalation)

**When:** `manage_iam_policy.{sh,ps1}` only ever **creates or updates** a policy to match a
versioned statements file. Deleting a policy is refused by the T2 script (it points here)
because removing a policy can **instantly revoke access** for groups/automation and break
running workloads.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand.
- [ ] Confirm **nothing depends** on the policy: search for groups/dynamic-groups/automation
      relying on its statements. `oci iam policy get --policy-id <POLICY_OCID>` and review.
- [ ] A **rollback copy** of the statements is saved (so you can recreate via the T2 script).

### Commands (copy-paste, run by a human)
```bash
# 1) Capture current statements for rollback (read-only):
oci iam policy get --policy-id <POLICY_OCID> --query 'data.statements' > /tmp/policy_rollback.json
# 2) Delete:
oci iam policy delete --policy-id <POLICY_OCID> --force
# 3) If you must restore: recreate via the T2 path from the saved file:
#    manage_iam_policy.sh --name <NAME> --statements-file /tmp/policy_rollback.json --execute
```
> 19c/23ai-agnostic (pure OCI IAM). The token is never logged.

### Rollback / abort
There is no undo for a delete, but the saved `/tmp/policy_rollback.json` lets you recreate
the identical policy with the T2 script. Recreate **before** access-dependent workloads run.

---

<a id="terminate-resource"></a>
## A2. Terminate / scale-down a DB resource — TIER 3 (DESTRUCTIVE)

**Anchor:** `#terminate-resource` · **task-id:** `provision-adb` / `provision-base-db` (terminate escalation)

**When:** the provisioning scripts (`provision_autonomous_db`, `provision_base_db`) only ever
**create** (idempotently). **Terminating** an ADB, Base DB system, or VM cluster is refused
and pointed here — it **destroys the database and its automatic backups** (subject to
retention) and is irreversible.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand; decommission approved by data owner.
- [ ] **Final backup** taken and verified (cloud long-term backup or Data Pump export to
      Object Storage) — see the backup-and-recovery / lifecycle skills.
- [ ] Confirmed **no application** still points at the resource (connection audit).
- [ ] Correct OCID triple-checked (terminating the wrong DB is catastrophic).

### Commands (copy-paste, run by a human)
```bash
# Autonomous DB (optionally take a long-term backup first):
oci db autonomous-database create-backup --autonomous-database-id <ADB_OCID> \
  --display-name final-<date> --retention-in-days 365 --is-long-term-backup true --wait-for-state ACTIVE
oci db autonomous-database delete --autonomous-database-id <ADB_OCID> --force --wait-for-state TERMINATED

# Base Database system (terminates ALL databases on it):
oci db system terminate --db-system-id <DBSYSTEM_OCID> --force --wait-for-state TERMINATED

# ExaCC/ExaDB VM cluster (only after every DB on it is migrated/decommissioned):
oci db cloud-vm-cluster delete --cloud-vm-cluster-id <VMCLUSTER_OCID> --force --wait-for-state TERMINATED
```
> 19c/23ai-agnostic. The Exadata **Infrastructure** itself is Oracle-managed; you delete
> VM clusters/DB systems, not cells.

### Rollback / abort
None after termination. Recovery is **restore-from-backup into a freshly provisioned
resource** (re-provision via the T2 script, then restore the final backup — backup skill).
This is why the verified final backup in pre-flight is mandatory.

---

## Cross-references & escalation
- **Cloud config (T1/T2)** — ADB/patch monitoring, provisioning, backup-retention,
  auto-scaling, IAM policy create/update — live in this skill's `scripts/` and `sql/`.
- **Exadata cell / Smart Scan / IORM tuning** -> the **Exadata skill**.
- **RAC node add/delete, clusterware RCA, services** -> the **RAC/HA skill**.
- **Data Guard role transitions / standby build** -> the **Data Guard / HA skill**.
- **RU/patch mechanics, AutoUpgrade, 19c->23ai upgrade** -> the **patching/upgrade skill**.
- **Restore/recover, long-term backup, PITR** -> the **backup-and-recovery skill**.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is asked to "just migrate/scale/terminate," the correct response is to print
  the relevant section, log `outcome=blocked code=6`, and wait for a human with a token.
- **Version deltas (19c vs 23ai)** are consolidated in `references/version-notes.md`.
