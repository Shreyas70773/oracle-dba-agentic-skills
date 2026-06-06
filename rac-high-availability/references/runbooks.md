# Oracle DBA - RAC / High Availability: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / RECOVERY / HA / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that restores OCR/voting, adds/removes a node,
>   changes the SCAN name/VIP set, remediates an eviction, rolling-patches GI, or
>   rolls out the full Application Continuity client architecture. By design. (The
>   only RAC scripts that self-execute are the **T1** read-only diagnostics and the
>   **T2** reversible instance/service/VIP/SCAN/OCR-backup operations - see the
>   skill's `scripts/`.)
> - Each runbook requires a **human-supplied approval token / change ticket** at
>   runtime, enforced by `require_approval_token` (Bash) / `Require-ApprovalToken`
>   (PowerShell) from `_common/scripts/lib.{sh,ps1}`.
> - Workflow: **a human operator reads the runbook, completes the pre-flight
>   checklist, obtains an approval token, then runs the exact commands by hand.**
>   "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not restore, do not fence, do not
> reconfigure the cluster.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`** (e.g. `STARTUP`/`SHUTDOWN`, `ALTER SYSTEM`
  reconfiguration). When SYSDBA is required, the operator supplies that privileged
  connection **interactively** - it is never the default and never auto-executed.
- **Host tools - `crsctl`, `srvctl`, `ocrconfig`, `ocrcheck`, `olsnodes`, `cluvfy`,
  `gridSetup.sh`/`addnode`/`deletenode`, `srvctl`, `asmcmd`** - run on the host and
  **cannot** go through the SQLcl MCP server (restricted to in-DB SQL/PL-SQL, no host
  commands). They are executed by a human operator from a shell, and would later be
  fronted by a guarded `oracle-dba-ops` MCP. They use **OS / Grid-owner
  authentication**; OCR/voting operations and `ocrconfig -manualbackup`/`-restore`
  require **root**. Never put DB credentials on a GI command line.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<DB_UNIQUE_NAME>` are values you
  substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each
  significant event with `log_event rac <task> T3 false <outcome> ...`.
  Canonical log paths:
  - Linux:   `/var/log/oracle-dba/rac/rac.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/rac/rac.log`
- **Approval gate (every section).** Before any structural / recovery step, the
  operator must pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token rac <task-id> \
    ".claude/skills/oracle-dba/rac-high-availability/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill rac -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/rac-high-availability/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, on-prem. Per-version deltas are called out inline and summarised in
  `references/version-notes.md`.

### Standard placeholders (substitute everywhere below)

| Placeholder | Meaning | Example |
|-------------|---------|---------|
| `<GRID_HOME>` | Grid Infrastructure ORACLE_HOME | `/u01/app/19.0.0/grid` |
| `<GRID_BASE>` | GI ORACLE_BASE (diag root) | `/u01/app/grid` |
| `<DB_UNIQUE_NAME>` | clustered database unique name | `ORCLCDB` |
| `<INSTANCE>` | RAC instance name | `ORCLCDB1` |
| `<SERVICE>` | service / network name | `OLTP_SVC` |
| `<NODE>` / `<NEW_NODE>` | cluster node host name | `racnode1` / `racnode3` |
| `<SCAN_NAME>` | SCAN name (DNS/GNS) | `cluster-scan` |
| `<DISKGROUP>` | ASM disk group holding OCR/voting | `+OCRVOTE` |

### Universal pre-flight checklist (applies to EVERY runbook below)

- [ ] Read the whole section first; identify the decision branches.
- [ ] Confirm the topology with the **read-only** tools BEFORE acting:
      `scripts/clusterware_diag.sh` (host) and `connect_db rac rac-topology
      "@sql/rac_topology.sql"` (in-DB).
- [ ] Take a fresh **OCR manual backup** (`scripts/ocr_backup.sh manualbackup
      --execute`, root) and confirm automatic OCR/voting backups exist
      (`scripts/ocr_backup.sh list`).
- [ ] Confirm a current database backup exists (coordinate with the
      backup-and-recovery skill) if the change can touch the database.
- [ ] Verify the GI software/active version: `crsctl query crs activeversion`,
      `crsctl query crs softwareversion`.
- [ ] Announce/lock a maintenance window; ensure FAN/ONS-aware clients can drain.
- [ ] Obtain a real change ticket and export it as `ODB_APPROVAL_TOKEN`.
- [ ] Run the section's gate (`require_approval_token rac <task> ...#<anchor>`).

---

## Table of contents (all TIER 3)

1. [`#cluster-install`](#cluster-install) - RAC cluster installation & configuration (fresh GI/RAC install)
2. [`#ocr-voting`](#ocr-voting) - OCR / voting-disk restore, replace, repair, move
3. [`#eviction-remediation`](#eviction-remediation) - node eviction / split-brain remediation
4. [`#node-add-remove`](#node-add-remove) - add / delete a cluster node
5. [`#vip-scan-structural`](#vip-scan-structural) - new node VIP / change SCAN name or VIP set
6. [`#app-continuity`](#app-continuity) - Application Continuity end-to-end rollout
7. [`#interconnect-tuning`](#interconnect-tuning) - private interconnect / HAIP / Cache Fusion remediation
8. [`#gi-rolling-restart`](#gi-rolling-restart) - rolling GI / RU patch, cluster-wide restart

---

## 1. RAC cluster installation & configuration - TIER 3 {#cluster-install}

### When it applies
You are standing up a **fresh** Oracle Grid Infrastructure / RAC cluster (first
install of Clusterware + ASM, then the RAC database) on two or more nodes. This is a
greenfield install, **not** adding a node to an existing cluster (that is
`#node-add-remove`) and not patching (that is `#gi-rolling-restart`). **It creates the
cluster registry, voting disks, SCAN, VIPs and network identity from nothing - it is
root/SYSDBA-interactive and NEVER self-executes.** There is deliberately no
`.sh`/`.ps1` automation for a fresh install.

### Pre-flight (plus universal list)
- [ ] **OS / kernel prereqs** on every node: required packages/RPMs, kernel
      parameters (`kernel.shmmax`, `shmall`, `sem`, `file-max`, `aio-max-nr`),
      `ulimit` (nofile/nproc/stack), **swap** sized per memory, and **HugePages**
      configured for the SGA. Confirm with `cluvfy comp sys -p crs` (or `-p
      database`).
- [ ] **Users / groups**: `grid` and `oracle` owners with `oinstall`, `asmdba`,
      `dba`, `asmadmin` groups consistent (same UID/GID) across all nodes.
- [ ] **SSH user equivalence** for the Grid owner across all nodes (passwordless),
      verified by `cluvfy`'s SSH setup or `gridSetup`'s built-in SSH configuration.
- [ ] **Shared storage / ASM disk discovery**: candidate disks visible and identical
      on every node (`ls -l /dev/oracleasm/*` or the multipath/udev/ASMFD paths),
      correct ownership/permissions, ASM disk-discovery string decided
      (`AFD:*` / `/dev/oracleasm/*` / `/dev/mapper/*`). One disk group for
      **OCR/voting** (normal/high redundancy, >=3 failgroups for high).
- [ ] **Networking**: public + **private interconnect** NICs identical on all nodes;
      **DNS** with 3 A-records for the **SCAN** name (or **GNS** delegated subdomain),
      **node VIPs** resolvable, `/etc/hosts` correct, **NTP/chrony** in slewing mode
      (or Oracle Cluster Time Sync if no NTP). Confirm MTU/jumbo-frame consistency on
      the private network.
- [ ] **Time sync**: `chronyd`/`ntpd` running and consistent, or CTSS will be used.
- [ ] **Pre-install cluster verification** passes:
      `cluvfy stage -pre crsinst -n <NODE1>,<NODE2> -verbose` (and
      `cluvfy comp nodecon -n <NODE1>,<NODE2>` for interconnect).
- [ ] Approval token. Gate: `require_approval_token rac cluster-install ...#cluster-install`.

### Read-only assessment (safe, before installing)
```bash
# Run from the staged GI software home (Grid owner). All read-only:
<GRID_HOME>/runcluvfy.sh stage -pre crsinst -n <NODE1>,<NODE2> -verbose
<GRID_HOME>/runcluvfy.sh comp nodecon       -n <NODE1>,<NODE2> -verbose   # interconnect
<GRID_HOME>/runcluvfy.sh comp sys -p crs    -n <NODE1>,<NODE2>            # OS prereqs
# Confirm shared ASM disk visibility (same on every node):
<GRID_HOME>/bin/kfod disks=all status=true asm_diskstring='<DISCOVERY_STRING>'
```

### Install Grid Infrastructure (19c - image-based gridSetup, Grid owner then root)
```bash
# 19c GI is installed by extracting the gold image INTO the Grid home, then running
# gridSetup.sh from that home (image-based; there is no separate runInstaller unzip).
# Silent example with a response file (or run gridSetup.sh interactively):
<GRID_HOME>/gridSetup.sh -silent -responseFile <GRID_HOME>/install/response/gridsetup.rsp \
   INVENTORY_LOCATION=/u01/app/oraInventory \
   oracle.install.option=CRS_CONFIG \
   ORACLE_BASE=<GRID_BASE> \
   oracle.install.asm.diskGroup.name=OCRVOTE \
   oracle.install.asm.diskGroup.redundancy=NORMAL \
   oracle.install.asm.diskGroup.disks='<DISK1>,<DISK2>,<DISK3>' \
   oracle.install.crs.config.clusterNodes=<NODE1>:<NODE1>-vip,<NODE2>:<NODE2>-vip \
   oracle.install.crs.config.gpnp.scanName=<SCAN_NAME> \
   oracle.install.crs.config.gpnp.scanPort=1521
# When prompted (or after a silent install), run the ROOT scripts IN ORDER, one node
# at a time, FIRST node to completion before the rest:
sudo /u01/app/oraInventory/orainstRoot.sh        # on each node (first install only)
sudo <GRID_HOME>/root.sh                          # on NODE1 first, wait for success, then NODE2...
# Finish the config assistants (Grid owner):
<GRID_HOME>/gridSetup.sh -executeConfigTools -responseFile <...>/gridsetup.rsp -silent
#   (equivalently the older configToolAllCommands flow on some releases)
```

### Install Grid Infrastructure (23ai - gold image + gridSetup, Grid owner then root)
```bash
# 23ai keeps the 19c image-based model. Stage the gold image into the Grid home and run:
<GRID_HOME>/gridSetup.sh -silent -responseFile <...>/gridsetup.rsp <same CRS_CONFIG vars as above>
# Root orchestration on 23ai is via rootcrs.sh (root.sh delegates to it):
sudo /u01/app/oraInventory/orainstRoot.sh
sudo <GRID_HOME>/root.sh                          # NODE1 first to completion, then each other node
#   (root.sh invokes <GRID_HOME>/crs/install/rootcrs.sh -init/-postpatch as needed)
<GRID_HOME>/gridSetup.sh -executeConfigTools -responseFile <...>/gridsetup.rsp -silent
```

### Create additional ASM disk groups + the RAC database (Grid / oracle owner)
```bash
# Data/reco disk groups (asmca silent, Grid owner):
<GRID_HOME>/bin/asmca -silent -createDiskGroup -diskGroupName DATA \
   -redundancy EXTERNAL -disk '<DATA_DISKS>'
# Install the RAC DB software (oracle owner) then create the clustered DB (dbca):
<DB_HOME>/runInstaller -silent -responseFile <...>/db_install.rsp   # 19c
#   (23ai: <DB_HOME>/runInstaller / gold-image equivalent)
sudo <DB_HOME>/root.sh                              # on each node when prompted
<DB_HOME>/bin/dbca -silent -createDatabase -templateName General_Purpose.dbc \
   -gdbName <DB_UNIQUE_NAME> -sysPassword <prompted> -systemPassword <prompted> \
   -storageType ASM -diskGroupName DATA -nodelist <NODE1>,<NODE2> \
   -databaseConfigType RAC
#   Passwords are supplied INTERACTIVELY / via secure secret store - NEVER on argv.
```

### Post-install verification
```bash
crsctl check cluster -all                          # CRS/CSS/EVM up on every node
crsctl query crs activeversion                     # expected GI release
crsctl query crs softwareversion
olsnodes -n -i -s -t                               # nodes Active/Online with VIPs
ocrcheck                                            # OCR integrity + locations
crsctl query css votedisk                           # >=3 voting files (normal/high redundancy)
srvctl status scan                                  # all SCAN VIPs running
srvctl status scan_listener                         # all SCAN listeners running
srvctl status database -d <DB_UNIQUE_NAME>          # all instances OPEN
```
Then run `scripts/clusterware_diag.sh` and
`connect_db rac rac-topology "@sql/rac_topology.sql"` for a full read-only snapshot.

### Rollback / deconfig guidance
A failed or abandoned install is removed by **deconfiguring** the stack, not by
deleting files:
```bash
# Deconfigure CRS on each node (root), LAST node with -lastnode:
sudo <GRID_HOME>/crs/install/rootcrs.sh -deconfig -force            # on each non-last node
sudo <GRID_HOME>/crs/install/rootcrs.sh -deconfig -force -lastnode  # on the final node
# Then deinstall the software homes (Grid/oracle owner):
<GRID_HOME>/deinstall/deinstall
```
Do not hand-edit OCR/voting or `/etc/oratab`; let `rootcrs.sh -deconfig` and
`deinstall` clean up. 19c & 23ai: same image-based `gridSetup` install and
`rootcrs.sh -deconfig`/`deinstall` rollback model; confirm the exact response-file
keys against the running release's documentation.

---

## 2. OCR / voting-disk restore, replace, repair, move - TIER 3 {#ocr-voting}

### When it applies
OCR reports logical corruption (`ocrcheck` integrity failure), an OCR/voting disk
group is lost, or you must relocate OCR/voting to a new ASM disk group. **This
rewrites the cluster registry / quorum - not reversible without a backup.**

### Pre-flight (plus universal list)
- [ ] You have a known-good OCR backup: `ocrconfig -showbackup` (and a fresh manual
      backup from the universal checklist).
- [ ] Root access on all nodes. Identify the OCR/voting disk group health via ASM.
- [ ] Approval token. Gate: `require_approval_token rac ocr-voting ...#ocr-voting`.

### Read-only assessment (safe)
```bash
ocrcheck                              # integrity + which devices
ocrconfig -showbackup                 # automatic + manual backups
crsctl query css votedisk             # voting files + status
```

### Restore OCR from backup (root, with CRS down cluster-wide)
```bash
# As root on each node, stop the stack, then restore OCR on one node:
<GRID_HOME>/bin/crsctl stop crs -f                 # on ALL nodes
<GRID_HOME>/bin/crsctl start crs -excl -nocrs      # exclusive, no CRSD, on the restoring node
ocrconfig -restore <GRID_BASE>/cdata/<cluster>/backup00.ocr   # pick the right backup
ocrcheck                                           # verify integrity
<GRID_HOME>/bin/crsctl stop crs -f
<GRID_HOME>/bin/crsctl start crs                   # restart normally on all nodes
```

### Replace / add / delete an OCR location (root, CRS up)
```bash
ocrconfig -add    +<DISKGROUP>          # add a mirror OCR location
ocrconfig -replace <old> -replacement +<DISKGROUP>
ocrconfig -delete <location>            # remove an OCR location (keep >=1)
```

### Recreate voting disks (root)
```bash
crsctl replace votedisk +<DISKGROUP>    # moves/recreates voting files into the DG
crsctl query css votedisk               # verify new set
```

### Verification
```bash
ocrcheck && crsctl query css votedisk && crsctl check cluster -all
```
Then re-run `scripts/clusterware_diag.sh`.

### Rollback / abort guidance
If a restore goes wrong, restore again from an **earlier** good `ocrconfig
-showbackup` copy. Do NOT `OPEN` the database until `crsctl check cluster -all` and
`ocrcheck` are clean. 19c & 23ai: identical `ocrconfig`/`crsctl` surface.

---

## 3. Node eviction / split-brain remediation - TIER 3 {#eviction-remediation}

### When it applies
A node was evicted/fenced/rebooted (ORA-29740, "removed from the cluster", CSS
heartbeat loss). You must find the cause and safely rejoin/stabilise. **You are
operating on a fractured or fenced cluster.**

### Pre-flight (plus universal list)
- [ ] Evidence collected: `scripts/eviction_evidence.sh --hours <N>` (host) and
      `connect_db rac eviction-forensics "@sql/eviction_forensics.sql"` (in-DB).
- [ ] Approval token. Gate: `require_approval_token rac eviction-remediation ...#eviction-remediation`.

### Root-cause first (read the bundle, do not act blind)
Open `ocssd.log`/`ocssd.trc` from the evidence bundle and find the FIRST of:
- **network heartbeat** loss → private interconnect / NIC / switch fault → see `#interconnect-tuning`.
- **disk heartbeat** / votedisk timeout → SAN / multipath / voting-disk I/O → see `#ocr-voting`.
- **missed checkin** → node hang / CPU starvation / swap / VM stun → OS/hypervisor fix.

### Stabilise / rejoin (root)
```bash
crsctl check cluster -all                          # current membership
crsctl stat res -t -init                           # ohasd-local resources
# On the evicted node, after the OS/network/storage cause is fixed:
crsctl stop  crs -f
crsctl start crs                                   # let it rejoin
olsnodes -n -i -s -t                               # confirm it is Active/Online
```

### Verification
```bash
crsctl check cluster -all
```
In-DB: `connect_db rac cluster-status "@sql/cluster_status.sql"` shows all instances
OPEN; `connect_db rac eviction-forensics "@sql/eviction_forensics.sql"` shows the
reconfiguration completed and no new eviction hits.

### Rollback / abort guidance
There is no "undo" for an eviction - the goal is a clean rejoin. If the node keeps
getting evicted, keep it down and escalate the interconnect/storage cause rather than
fighting the fence. 19c & 23ai: same CSS/CRS behaviour.

---

## 4. Add / delete a cluster node - TIER 3 {#node-add-remove}

### When it applies
Scale the cluster out (`addnode`) or retire a node (`deletenode`). **Changes cluster
membership and OCR; coordinate with storage/network teams.**

### Pre-flight (plus universal list)
- [ ] Cluster verification passes for the new node:
      `cluvfy stage -pre nodeadd -n <NEW_NODE>`.
- [ ] SSH equivalence, identical OS/kernel/storage/network config on the new node.
- [ ] Approval token. Gate: `require_approval_token rac node-add-remove ...#node-add-remove`.

### Add a node (Grid owner, then root)
```bash
cluvfy stage -pre nodeadd -n <NEW_NODE>
<GRID_HOME>/addnode/addnode.sh "CLUSTER_NEW_NODES={<NEW_NODE>}" \
   "CLUSTER_NEW_VIRTUAL_HOSTNAMES={<NEW_NODE>-vip}"
# Run root.sh on <NEW_NODE> when prompted.
srvctl add instance -d <DB_UNIQUE_NAME> -i <INSTANCE> -n <NEW_NODE>   # admin-managed DB
crsctl check cluster -all && olsnodes -n -i -s -t
```

### Delete a node (drain, then remove)
```bash
srvctl stop  instance -d <DB_UNIQUE_NAME> -i <INSTANCE> -o immediate
srvctl remove instance -d <DB_UNIQUE_NAME> -i <INSTANCE>
# Deconfigure GI on the node being removed (root on that node):
<GRID_HOME>/crs/install/rootcrs.sh -deconfig -force
# From a surviving node (root):
crsctl delete node -n <NODE>
cluvfy stage -post nodedel -n <NODE>
```

### Verification
`olsnodes -n -i -s -t`, `crsctl check cluster -all`, `srvctl status database -d
<DB_UNIQUE_NAME>`, then `scripts/clusterware_diag.sh`.

### Rollback / abort guidance
Adding a node is reversed by the delete-node flow; a half-added node should be
`deconfig`-ed before retrying. 19c & 23ai: same `addnode`/`deletenode` flow (23ai
uses the same gold-image/`gridSetup` model as 19c).

---

## 5. New node VIP / change SCAN name or VIP set - TIER 3 {#vip-scan-structural}

### When it applies
Add a brand-new node VIP, change the SCAN **name**, or change the SCAN **VIP
addresses** (DNS/GNS). **This is a network-identity change** - clients and DNS/GNS
must agree. (Runtime VIP/SCAN stop/start and the SCAN **port** change are the T2
`scripts/vip_scan_config.*` path - NOT this runbook.)

### Pre-flight (plus universal list)
- [ ] Network/DNS team has the new SCAN name / VIPs ready (3 A-records or GNS).
- [ ] Approval token. Gate: `require_approval_token rac vip-scan-structural ...#vip-scan-structural`.

### Add a new node VIP (root)
```bash
srvctl add vip -n <NEW_NODE> -A <NEW_NODE>-vip/<netmask>/<if> -k <netnum>
srvctl start vip -n <NEW_NODE>
srvctl status vip -n <NEW_NODE>
```

### Change SCAN name / VIP set (root; DNS/GNS updated first)
```bash
srvctl stop  scan_listener
srvctl stop  scan
srvctl modify scan -n <SCAN_NAME>          # re-reads DNS/GNS for the new VIP set
srvctl modify scan_listener -u             # update SCAN listeners to match
srvctl start scan
srvctl start scan_listener
srvctl config scan && srvctl status scan
```

### Verification
`srvctl config scan`, `srvctl status scan_listener`, and client `nslookup
<SCAN_NAME>` resolve to the expected 3 VIPs. Confirm `remote_listener` still resolves
to the SCAN: `connect_db rac lb-check "@sql/load_balancing_check.sql"`.

### Rollback / abort guidance
Revert by re-pointing DNS/GNS and re-running `srvctl modify scan` with the previous
name/VIPs. A new node VIP is removed with `srvctl stop vip` + `srvctl remove vip`.
19c & 23ai: identical `srvctl scan/vip` surface.

---

## 6. Application Continuity end-to-end rollout - TIER 3 {#app-continuity}

### When it applies
Standing up Application Continuity (or SELECT TAF) **fully** - creating the service,
setting the server-side replay attributes, and wiring FAN/ONS-aware, replay-capable
clients (UCP / JDBC-replay / OCI), plus planned-switch session draining. (Flipping
attributes on an **existing** service is the T2 `scripts/configure_service_ac.*`
path; in-DB tuning is `sql/service_set_lb_attrs.sql` - those are NOT this runbook.)

### Pre-flight (plus universal list)
- [ ] Decide AC (transactional replay) vs classic SELECT TAF for the workload.
- [ ] Client stack is replay-capable (UCP, JDBC with replay datasource, or OCI).
- [ ] Approval token. Gate: `require_approval_token rac app-continuity ...#app-continuity`.

### Create the cluster-managed service with AC attributes (Grid owner)
```bash
srvctl add service -d <DB_UNIQUE_NAME> -s <SERVICE> \
   -preferred <INSTANCE> -available <other_instance> \
   -failovertype TRANSACTION -commit_outcome TRUE -failover_restore AUTO \
   -replay_init_time 300 -retention 86400 -session_state DYNAMIC \
   -drain_timeout 60 -stopoption IMMEDIATE -notification TRUE \
   -clbgoal SHORT -rlbgoal SERVICE_TIME            # server-side CLB + RLB
srvctl start service -d <DB_UNIQUE_NAME> -s <SERVICE>
```
(Once the service EXISTS, future attribute drift-correction is the T2 helper
`scripts/configure_service_ac.sh set-ac -d <DB_UNIQUE_NAME> -s <SERVICE> --execute`.)

### Client side (the part srvctl cannot do)
- Connect ONLY via the SCAN + the AC service name (never instance/SID).
- Use a replay datasource: UCP `oracle.ucp.jdbc.PoolDataSourceImpl` /
  `OracleDataSourceImpl` with replay, or OCI with session pooling.
- Verify FAN is delivered (ONS/auto-ONS); confirm `aq_ha_notifications=TRUE`.

### Planned switch with drain (Grid owner)
```bash
srvctl relocate service -d <DB_UNIQUE_NAME> -s <SERVICE> \
   -oldinst <INSTANCE> -newinst <other_instance> -drain_timeout 60 -stopoption IMMEDIATE
```

### Verification
`connect_db rac taf-status "@sql/services_taf_status.sql"` shows
`FAILOVER_TYPE=TRANSACTION` (AC) / `SESSION` (TAF) and the replay columns as intended;
draw a real failover/relocation test and confirm sessions replay without app error.

### Rollback / abort guidance
Set the service back: `srvctl modify service ... -failovertype NONE` (or re-run the
T2 `set-taf`/`set-ac` helper). Removing the service is the T2
`scripts/rac_service.sh remove ... --confirm-remove` path. 19c & 23ai: AC attribute
set is the same; 23ai adds finer drain/session-state controls and transparent-AC
coverage (opt in here, not in the T2 helper).

---

## 7. Private interconnect / HAIP / Cache Fusion remediation - TIER 3 {#interconnect-tuning}

### When it applies
`sql/interconnect_health.sql` shows high `gc cr/current block receive time`
(>15 ms), climbing `gc blocks lost`, or the wrong (public/management) NIC is in use.
**Changes touch the OS network and the GI private interconnect - cluster-wide.**

### Pre-flight (plus universal list)
- [ ] Read-only baseline captured: `connect_db rac interconnect-health
      "@sql/interconnect_health.sql"` and `oifcfg getif`.
- [ ] Network team confirms the private NIC, MTU/jumbo-frame, and switch config.
- [ ] Approval token. Gate: `require_approval_token rac interconnect-tuning ...#interconnect-tuning`.

### Inspect (Grid owner, read-only)
```bash
oifcfg getif                          # which interfaces are public/cluster_interconnect
crsctl stat res -t -init              # HAIP (ora.cluster_interconnect.haip) state
```

### Add / change the private interconnect (Grid owner, then bounce CRS)
```bash
oifcfg setif -global <if>/<subnet>:cluster_interconnect,asm   # add a private NIC
oifcfg delif -global <if>/<subnet>                            # remove an old one
# A CRS restart (rolling, node by node) is required to pick up interconnect changes:
#   -> follow #gi-rolling-restart to stop/start CRS one node at a time.
```

### Verification
`oifcfg getif`, then re-run `sql/interconnect_health.sql`: confirm
`GV$CLUSTER_INTERCONNECTS` shows the DEDICATED private NIC (`is_public=NO`), avg gc
receive time back under threshold, and `gc blocks lost` no longer climbing.

### Rollback / abort guidance
Re-add the previous interface with `oifcfg setif` and bounce CRS. Never delete the
last private interconnect. MTU/jumbo changes must be consistent end-to-end (NIC +
switch). 19c & 23ai: same `oifcfg`/HAIP model.

---

## 8. Rolling GI / RU patch, cluster-wide restart - TIER 3 {#gi-rolling-restart}

### When it applies
Apply a Grid Infrastructure Release Update in rolling fashion, or stop/start the
whole GI stack one node at a time (e.g. to pick up an interconnect/OCR change).
**Coordinate with the patching-upgrades skill for the actual RU/OPatch steps.**

### Pre-flight (plus universal list)
- [ ] Patch staged; `opatchauto`/`opatch lspatches` verified; rollback patch known.
- [ ] One node at a time; services relocate to surviving nodes first.
- [ ] Approval token. Gate: `require_approval_token rac gi-rolling-restart ...#gi-rolling-restart`.

### Rolling stop/start of one node (drain services first)
```bash
# Drain/relocate services off <NODE> (T2 helper is fine for the relocation):
srvctl relocate service -d <DB_UNIQUE_NAME> -s <SERVICE> \
   -oldinst <INSTANCE> -newinst <other_instance> -drain_timeout 60
# Stop the stack on this node only (root):
<GRID_HOME>/bin/crsctl stop crs
#   ... apply the RU here (see patching-upgrades skill / opatchauto) ...
<GRID_HOME>/bin/crsctl start crs
crsctl check cluster -all                  # confirm this node rejoined
```
Repeat node by node. Keep a quorum of nodes up at all times.

### Verification
After all nodes: `crsctl query crs activeversion` reflects the new RU,
`crsctl check cluster -all` clean, all instances OPEN
(`connect_db rac cluster-status "@sql/cluster_status.sql"`), services back on their
preferred instances (`scripts/rac_service.sh status -d <DB_UNIQUE_NAME> -s <SERVICE>`).

### Rollback / abort guidance
Roll back the RU per the patching skill (`opatchauto rollback`), node by node, in the
reverse order. If a node will not rejoin after patching, keep it down and treat it as
an eviction (`#eviction-remediation`) until the cause is found. 19c & 23ai: same
rolling-RU model; confirm the RU is certified for the running release.

---

### Cross-references
- In-DB diagnostics: `sql/rac_topology.sql`, `sql/cluster_status.sql`,
  `sql/interconnect_health.sql`, `sql/eviction_forensics.sql`,
  `sql/service_inventory.sql`, `sql/services_taf_status.sql`,
  `sql/load_balancing_check.sql`.
- Host diagnostics / T2 ops: `scripts/clusterware_diag.*`,
  `scripts/eviction_evidence.*`, `scripts/ocr_backup.*`,
  `scripts/rac_instance_control.*`, `scripts/rac_service.*`,
  `scripts/configure_service_ac.*`, `scripts/vip_scan_config.*`,
  `scripts/lb_config.*` (gated CLB/RLB/FAN tuning wrapper).
- Per-version deltas: `references/version-notes.md`.
- Related skills: patching-upgrades (RU/OPatch), data-guard-disaster-recovery
  (role transitions), backup-and-recovery (DB restore), space-storage-management
  (ASM disk groups for OCR/voting).
