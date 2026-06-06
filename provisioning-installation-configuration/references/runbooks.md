# Oracle DBA - Provisioning, Installation & Configuration: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **Every procedure in this file is TIER 3** (architecture/design, structural,
> destructive, or SYSDBA/host-level beyond the T2 self-execute bar). Per the
> `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - The T1/T2 scripts in `scripts/` deliberately STOP and point here for the structural
>   / from-scratch / destructive variants (binary installs, custom CREATE DATABASE,
>   DROP DATABASE/DISKGROUP, character-set change, block-size design, fixed-user link
>   passwords).
> - Each requires a **human-supplied approval token / change ticket** at runtime, enforced
>   by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell) from
>   `_common/scripts/lib.{sh,ps1}`.
> - Workflow: **a human operator reads the runbook, completes pre-flight, obtains an
>   approval token, then runs the exact commands below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant section** and **STOP** with exit code `EX_APPROVAL` (6) until a human supplies a
> valid token. Do not install, do not create/drop a database, do not change a character set.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step below
  explicitly says `AS SYSDBA`** — provisioning genuinely needs SYSDBA for `STARTUP
  NOMOUNT`, `CREATE DATABASE`, `ALTER DATABASE`, catalog builds. When SYSDBA is required
  the operator supplies that privileged connection **interactively** (OS auth `/ as
  sysdba`, or wallet) — never the default, never auto-executed.
- **ASM** work runs **AS SYSASM** on the local +ASM instance via OS (grid OS group) auth.
- **Installers / dbca / lsnrctl / cluvfy / root.sh** run as the **oracle/grid software
  owner** (root only where explicitly noted, e.g. `root.sh`). OS auth only.
- **Secrets**: Oracle Wallet / external password store only. SYS/SYSTEM and any DB
  passwords resolve from wallet aliases (`ODB_SYS_PWD_ALIAS`, `ODB_SYSTEM_PWD_ALIAS`,
  link/TNS aliases). **No plaintext** in argv, env, files, or these runbooks.
  Placeholders like `<ORACLE_HOME>` are values you substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each significant
  event with `log_event provisioning <task> T3 false <outcome> ...`. Canonical paths:
  - Linux:   `/var/log/oracle-dba/provisioning/provisioning.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/provisioning/provisioning.log`
- **Approval gate (every section).** Before any T3 step, the operator passes a real
  change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token provisioning <task-id> \
    ".claude/skills/oracle-dba/provisioning-installation-configuration/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill provisioning -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/provisioning-installation-configuration/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, EE,
  single-instance **and** Data Guard, on-prem. Per-version deltas are called out inline
  and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

1. [ ] **Change ticket / approval token** obtained and recorded. Maintenance/downtime
       window agreed with stakeholders.
2. [ ] **Right environment**: triple-check `ORACLE_HOME`, `ORACLE_SID`, `ORACLE_BASE`,
       `GRID_HOME`, host, target storage. Building/dropping the wrong thing is the classic
       catastrophe.
3. [ ] **Capacity**: free space for software home, datafiles, redo, FRA, temp/aux.
4. [ ] **OS prerequisites met** (kernel params, packages, groups, limits) — run the
       release-correct `oracle-database-preinstall-*` and `cluvfy`/orachk first.
5. [ ] **Backups / rollback anchor** for any change to an EXISTING database (spfile/pfile
       snapshot, guaranteed restore point, OS copy) — see the backup-and-recovery skill.
6. [ ] **Secrets are wallet-resolved** (`ODB_*_PWD_ALIAS` set); confirm `dba_ai_conn`
       reachable for post-checks. No plaintext anywhere.
7. [ ] **Data Guard awareness**: parameter/charset/storage standards must be applied
       consistently to primary AND standby; some changes (charset, block size) require
       coordinated planning across the configuration.
8. [ ] **Multitenant scope**: know whether you are acting on the **CDB root** or a **PDB**.
       19c is CDB-by-default; 23ai is CDB-only.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Oracle RDBMS binary installation | [`#rdbms-install`](#rdbms-install) | image/silent install + datapatch |
| 2 | Grid Infrastructure installation | [`#grid-install`](#grid-install) | GI install/config + ASM |
| 3 | Custom CREATE DATABASE (from scratch) | [`#custom-create`](#custom-create) | NOMOUNT + CREATE DATABASE + catalog |
| 4 | Character set / NLS configuration | [`#charset-nls`](#charset-nls) | DMU scan + charset change |
| 5 | Block size / storage standard | [`#blocksize-storage`](#blocksize-storage) | block size + storage design |
| 6 | ASM disk group management (add/drop/rebalance/drop DG) | [`#asm-dg-manage`](#asm-dg-manage) | ADD/DROP DISK, rebalance, DROP DISKGROUP |
| A1 | Fixed-user database link password | [`#dblink-fixed-user-password`](#dblink-fixed-user-password) | inline IDENTIFIED BY escape hatch |
| A2 | DROP DATABASE / delete database | [`#drop-database`](#drop-database) | destructive removal |
| A3 | Drop PDB | [`#pdb-drop`](#pdb-drop) | destructive PDB removal |

---

<a id="rdbms-install"></a>
## 1. Oracle RDBMS binary installation - TIER 3

**Anchor:** `#rdbms-install` · **task-id:** `rdbms-install`

### When it applies
Install an Oracle Database 19c or 23ai **software home** (binaries only; database
creation is §3 / DBCA). Modern installs are **image-based**: unzip the gold image into
the target `ORACLE_HOME`, then run the installer in setup mode. This is host-level,
runs as the **oracle** software owner (with `root.sh` as root), and is an architecture
decision (home location, edition, options, read-only home) — hence T3.

### Pre-flight checklist (plus universal list)
- [ ] OS certified for the release; `oracle-database-preinstall-19c` (19c) or
      `oracle-database-preinstall-23ai` (23ai) installed -> creates oracle user, groups
      (oinstall, dba, oper, backupdba, ...), kernel params, limits.
- [ ] Filesystem laid out: `ORACLE_BASE` (e.g. `/u01/app/oracle`), `ORACLE_HOME`
      (e.g. `/u01/app/oracle/product/19.0.0/dbhome_1`), Inventory (`oraInventory`).
- [ ] Gold-image zip staged and checksum-verified. Decide **read-only home** (`roohctl`).
- [ ] `cluvfy comp sys -p database` (or orachk/AHF) passes for the release.
- [ ] Approval token. Gate: `require_approval_token provisioning rdbms-install ...#rdbms-install`.

### Determine endianness / environment (read-only, safe)
```bash
. oraenv <<< NONE 2>/dev/null || true
uname -a ; cat /etc/os-release ; free -g ; df -h /u01
# Verify the preinstall package and groups:
id oracle ; rpm -q oracle-database-preinstall-19c   # or -23ai
```

### Execution (host install - run as the oracle software owner; root.sh as root)
> 19c and 23ai: **same image-based flow**; only the home version/RU differ.
```bash
# 1) Stage the image directly INTO the target home (image-based install).
export ORACLE_BASE=/u01/app/oracle
export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1      # 23ai: .../23.0.0/dbhome_1
mkdir -p "$ORACLE_HOME"
cd "$ORACLE_HOME"
unzip -q /stage/LINUX.X64_193000_db_home.zip                    # 23ai: the 23ai db_home zip

# 2) Optional: apply the latest RU during install (recommended).
#    Place the RU + latest OPatch under /stage and pass -applyRU.
$ORACLE_HOME/runInstaller -silent \
  -responseFile $ORACLE_HOME/install/response/db_install.rsp \
  oracle.install.option=INSTALL_DB_SWONLY \
  UNIX_GROUP_NAME=oinstall \
  INVENTORY_LOCATION=/u01/app/oraInventory \
  ORACLE_HOME=$ORACLE_HOME ORACLE_BASE=$ORACLE_BASE \
  oracle.install.db.InstallEdition=EE \
  oracle.install.db.OSDBA_GROUP=dba oracle.install.db.OSOPER_GROUP=oper \
  oracle.install.db.OSBACKUPDBA_GROUP=backupdba \
  oracle.install.db.OSDGDBA_GROUP=dgdba oracle.install.db.OSKMDBA_GROUP=kmdba \
  oracle.install.db.OSRACDBA_GROUP=racdba \
  -applyRU /stage/RU_<version>            # omit -applyRU to patch later with datapatch
  # add  -ignorePrereqFailure  ONLY for known/acceptable warnings, never to mask real gaps

# 3) Run the root scripts AS ROOT when prompted:
sudo $ORACLE_HOME/root.sh
# (first install on the host also: sudo /u01/app/oraInventory/orainstRoot.sh)

# 4) Optional read-only Oracle home:
$ORACLE_HOME/bin/roohctl -enable
```
> **23ai delta:** newer kernel/glibc floors and a different preinstall RPM
> (`oracle-database-preinstall-23ai`/`23c`); response-file keys are the same. AHF/orachk
> ship with the home. Record the exact image build + RU in the change ticket.

### Verification
```bash
$ORACLE_HOME/OPatch/opatch lpinventory          # home registered; RU level as expected
$ORACLE_HOME/bin/sqlplus -V                      # version string matches the target
ls -l $ORACLE_HOME/bin/oracle                    # binary present, correct perms (oracle:oinstall)
```
- [ ] Inventory shows the home at the intended version/RU.
- [ ] `log_event provisioning rdbms-install T3 false ok home=$ORACLE_HOME ...`.

### Rollback / abort guidance
- A **software-only** install creates no database — to back out, deinstall the home:
  `$ORACLE_HOME/deinstall/deinstall` (run as oracle), then remove the directory and the
  inventory entry. Nothing in any existing DB is touched by a SWONLY install.
- If `root.sh` fails: do **not** create a DB on the home. Fix the OS issue (perms,
  groups, oraInventory) and re-run `root.sh`; re-run the installer only if the home is
  corrupt.
- If a wrong edition/options were selected, deinstall and reinstall — do not try to
  "convert" the home in place.

---

<a id="grid-install"></a>
## 2. Grid Infrastructure installation - TIER 3

**Anchor:** `#grid-install` · **task-id:** `grid-install`

### When it applies
Install **Oracle Grid Infrastructure** (Oracle Restart for single-instance, or
Clusterware for RAC) to provide **ASM** and high-availability framework. Image-based,
runs as the **grid** owner with `root.sh`/`gridSetup` root steps. Architecture decision
(SIHA vs cluster, disk-group layout, network) -> T3. (ASM disk-group *creation* once GI
is up is the T2 `asm_diskgroup.{sh,ps1}`; *management* is §6.)

### Pre-flight checklist (plus universal list)
- [ ] Decide **Oracle Restart (SIHA)** (this skill's single_instance topology) vs RAC.
- [ ] `grid` user + groups (asmadmin, asmdba, asmoper) created by the preinstall RPM.
- [ ] Candidate ASM disks presented, partitioned, and labelled (ASMFilterDriver/ASMLib
      or udev rules) with correct ownership/permissions (`grid:asmadmin`).
- [ ] `GRID_HOME` (e.g. `/u01/app/19.0.0/grid`) and `ORACLE_BASE` for grid laid out.
- [ ] `cluvfy stage -pre crsinst` (RAC) / `cluvfy comp sys -p crs` passes.
- [ ] Approval token. Gate: `require_approval_token provisioning grid-install ...#grid-install`.

### Inspect candidate disks (read-only, safe)
```bash
# As grid: confirm disk discovery string finds the disks with correct perms.
ls -l /dev/oracleasm/disks/ 2>/dev/null || ls -l /dev/sd* 
$GRID_HOME/bin/asmcmd  # (only AFTER GI is up; pre-install, inspect at OS level)
```

### Execution (host install - run as the grid owner; root scripts as root)
> 19c and 23ai: **same image-based `gridSetup.sh` flow**; version/RU differ.
```bash
export ORACLE_BASE=/u01/app/grid
export GRID_HOME=/u01/app/19.0.0/grid          # 23ai: /u01/app/23.0.0/grid
mkdir -p "$GRID_HOME"; cd "$GRID_HOME"
unzip -q /stage/LINUX.X64_193000_grid_home.zip

# Oracle Restart (single instance + ASM) silent install with one disk group:
$GRID_HOME/gridSetup.sh -silent \
  -responseFile $GRID_HOME/install/response/gridsetup.rsp \
  INVENTORY_LOCATION=/u01/app/oraInventory \
  oracle.install.option=HA_CONFIG \
  ORACLE_BASE=$ORACLE_BASE \
  oracle.install.asm.OSDBA=asmdba oracle.install.asm.OSOPER=asmoper \
  oracle.install.asm.OSASM=asmadmin \
  oracle.install.asm.diskGroup.name=DATA \
  oracle.install.asm.diskGroup.redundancy=EXTERNAL \
  oracle.install.asm.diskGroup.AUSize=4 \
  oracle.install.asm.diskGroup.disks=/dev/oracleasm/disks/DISK1 \
  oracle.install.asm.diskGroup.diskDiscoveryString=/dev/oracleasm/disks/* \
  -applyRU /stage/GI_RU_<version>

# Root scripts AS ROOT when prompted:
sudo /u01/app/oraInventory/orainstRoot.sh       # first install on host
sudo $GRID_HOME/root.sh                          # configures Oracle Restart / CRS
# Then complete config tools:
$GRID_HOME/gridSetup.sh -executeConfigTools -silent -responseFile $GRID_HOME/install/response/gridsetup.rsp
```
> **23ai delta:** same `gridSetup.sh -silent`; newer prereqs/RU. RAC adds cluster nodes,
> SCAN, GNS, interconnect — that is the RAC/HA skill's domain; this skill covers SIHA.

### Verification
```bash
$GRID_HOME/bin/crsctl check has                  # Oracle Restart: "CRS-4638: Oracle High Availability Services is online"
$GRID_HOME/bin/srvctl status asm                 # ASM is running
$GRID_HOME/bin/crsctl stat res -t                # all resources ONLINE
$GRID_HOME/bin/asmcmd lsdg                        # DATA disk group MOUNTED
```
- [ ] ASM up, DATA disk group mounted, HAS/CRS online.
- [ ] `log_event provisioning grid-install T3 false ok grid_home=$GRID_HOME ...`.

### Rollback / abort guidance
- To back out before any DB uses ASM: `sudo $GRID_HOME/crs/install/roothas.sh -deconfig
  -force` (Oracle Restart) / `rootcrs.sh -deconfig` (cluster), then deinstall the GI home
  and remove the inventory entry. Disks remain (re-label/zero only if reusing).
- If `root.sh` fails mid-config: read `$GRID_HOME/install/*.log`, fix the underlying
  cause (disk perms, network, multicast), then `root.sh -deconfig -force` and re-run.
- Never reuse ASM disks that still carry headers without deliberately clearing them
  (`renamedg` / `dd` zero of the header) — accidental reuse risks data loss.

---

<a id="custom-create"></a>
## 3. Custom CREATE DATABASE (from scratch) - TIER 3

**Anchor:** `#custom-create` · **task-id:** `create-database-custom`

### When it applies
Build a database with a **hand-written `CREATE DATABASE`** statement and catalog scripts
(rather than DBCA) — when a template will not do or you need full control. SYSDBA, host
orchestration, multi-step. The T2 wrapper `create_database_custom.{sh,ps1}` VALIDATES and
RENDERS this plan; the steps below are run by the operator. (DBCA = the automated path,
`create_cdb_dbca.{sh,ps1}`.) Always a **multitenant CDB** (19c CDB-by-default; 23ai CDB-only).

### Pre-flight checklist (plus universal list)
- [ ] RDBMS home installed (§1). `ORACLE_HOME`/`ORACLE_SID` set; oratab entry planned.
- [ ] Datafile/redo destinations exist with space (`--data-dest`, `--redo-dest`).
- [ ] pfile prepared: `db_name`, `control_files`, `enable_pluggable_database=TRUE`,
      `db_block_size` (design decision — see §5), `sga_target`/`pga_aggregate_target`,
      `undo_management=AUTO`, `compatible`, `db_recovery_file_dest[_size]`.
- [ ] SYS/SYSTEM passwords resolvable from the wallet (`ODB_SYS_PWD_ALIAS`,
      `ODB_SYSTEM_PWD_ALIAS`); a `ODB_WALLET_READ_CMD` configured. **Never typed/logged.**
- [ ] Approval token. Gate: `require_approval_token provisioning create-database-custom ...#custom-create`.

### Execution (AS SYSDBA; run by the operator)
> 19c and 23ai: **identical `CREATE DATABASE`** (the skill's `sql/create_database_custom.sql`);
> `ENABLE PLUGGABLE DATABASE` is mandatory (23ai rejects non-CDB).
```bash
export ORACLE_SID=ORCL
sqlplus / as sysdba
SQL> STARTUP NOMOUNT PFILE='/u01/app/oracle/admin/ORCL/pfile/initORCL.ora';
-- SYS_PWD / SYSTEM_PWD are DEFINEd from the wallet by your wrapper at runtime, never typed:
SQL> @ .../sql/create_database_custom.sql
--    (DEFINE DB_NAME / DATA_DEST / REDO_DEST / CHARSET / NCHARSET + wallet-resolved SYS_PWD/SYSTEM_PWD)
```
Then build the data dictionary (run as the documented users; NOT through dba_ai_conn —
the DB is just being born):
```sql
-- still AS SYSDBA, CDB$ROOT:
@?/rdbms/admin/catalog.sql
@?/rdbms/admin/catproc.sql
-- multitenant catalog across containers:
$ perl $ORACLE_HOME/rdbms/admin/catcon.pl -u SYS -d $ORACLE_HOME/rdbms/admin -b catcon_log catproc.sql
-- as SYSTEM:
@?/sqlplus/admin/pupbld.sql
```
Persist + restart on an spfile, register networking, then hand off to dba_ai_conn:
```sql
SQL> CREATE SPFILE FROM PFILE='/u01/app/oracle/admin/ORCL/pfile/initORCL.ora';
SQL> SHUTDOWN IMMEDIATE;
SQL> STARTUP;
```
```bash
# oratab + listener + create the wallet-backed SQLcl saved connection dba_ai_conn for this DB,
# then everything else (PDB create, parameters, defaults) uses the T2 scripts.
```

### Verification
```bash
connect_db provisioning create-database-custom "@.../sql/cdb_verify.sql"   # CDB=YES, OPEN READ WRITE, registry VALID
```
- [ ] `V$DATABASE` CDB=YES, OPEN READ WRITE; `DBA_REGISTRY` components VALID; PDB$SEED present.
- [ ] `log_event provisioning create-database-custom T3 false ok db=ORCL ...`.

### Rollback / abort guidance
- Before the dictionary build completes you can `SHUTDOWN ABORT` and remove the
  half-created datafiles/controlfiles/redo, fix the pfile, and re-run from `STARTUP NOMOUNT`.
- A completed DB is removed via **DROP DATABASE** -> `#drop-database` (destructive).
- If `catalog`/`catproc` errors: do NOT open the DB to apps; re-run the failed script
  after fixing the cause (space, perms), then `utlrp` to recompile, then re-verify the
  registry before handing off.

---

<a id="charset-nls"></a>
## 4. Character set / NLS configuration - TIER 3

**Anchor:** `#charset-nls` · **task-id:** `charset-nls`

### When it applies
Set or **change** the database character set / national character set, or standardize
`NLS_*` parameters. **Changing an existing DB's character set is high-risk** (can corrupt
data if not a clean superset migration) and is **manual / no standard automation** — hence
T3. New databases should simply be created **AL32UTF8 / AL16UTF16** (the skill's defaults),
which avoids this procedure entirely.

### Pre-flight checklist (plus universal list)
- [ ] Confirm you truly need a change (vs creating the DB correctly). Prefer AL32UTF8.
- [ ] **Full backup** + a guaranteed restore point (backup-and-recovery skill) — a charset
      change can be destructive to data.
- [ ] Download the **Database Migration Assistant for Unicode (DMU)** (or use the legacy
      `csscan`/`csalter` only where DMU is unavailable).
- [ ] Quiesce the database (no user sessions) for the change window.
- [ ] Approval token. Gate: `require_approval_token provisioning charset-nls ...#charset-nls`.

### Assess current settings (read-only, safe, via dba_ai_conn)
```sql
SELECT * FROM nls_database_parameters
 WHERE parameter IN ('NLS_CHARACTERSET','NLS_NCHAR_CHARACTERSET');
SELECT value FROM v$nls_parameters WHERE parameter='NLS_CHARACTERSET';
-- Scan for data that would not convert (DMU does this comprehensively):
-- run DMU "Scan Database" and review exceptional/lossy/truncation data.
```

### Execution (DESTRUCTIVE-capable - token required; quiesced; AS SYSDBA)
> 19c and 23ai: same approach. **Direct `ALTER DATABASE CHARACTER SET` is only valid for a
> strict SUPERSET migration** (e.g. WE8MSWIN1252 -> AL32UTF8 is NOT a guaranteed superset
> for all data — DMU is the supported tool). Use DMU for anything non-trivial.
```text
# PREFERRED: DMU (GUI/CLI) — scan, fix exceptions, then convert. Follows a guided,
# validated path and handles CLOB/length-semantics edge cases. This is the supported
# method for 19c and 23ai.
```
Legacy/last-resort direct path (only after a clean DMU scan proving no lossy/truncation):
```sql
-- AS SYSDBA, restricted session, no other users:
SHUTDOWN IMMEDIATE;
STARTUP RESTRICT;
-- (csscan/csalter or DMU drives the actual conversion; the bare ALTER below is shown
--  for context and must NOT be run without a validated superset scan)
-- ALTER DATABASE CHARACTER SET AL32UTF8;        -- ONLY if proven superset & scanned clean
SHUTDOWN IMMEDIATE;
STARTUP;
```
Standardize NLS instance parameters (low-risk, via the T2 `spfile_parameter` script):
```bash
scripts/spfile_parameter.sh set --name nls_length_semantics --value CHAR --scope SPFILE --execute
# (session-level NLS_DATE_FORMAT etc. are set per-session, not changed here)
```
> **23ai delta:** newer Unicode/timezone data files; the conversion method is unchanged.
> Verify the TZ file version after any home change (patching skill).

### Verification
```sql
SELECT value FROM nls_database_parameters WHERE parameter='NLS_CHARACTERSET';   -- expected target
SELECT COUNT(*) FROM v$nls_valid_values WHERE parameter='CHARACTERSET' AND value='AL32UTF8';
-- application data spot-checks for any multi-byte columns; confirm no mojibake/truncation.
```
- [ ] DMU post-conversion report clean; app validates representative data.
- [ ] `log_event provisioning charset-nls T3 false ok charset=AL32UTF8 ...`.

### Rollback / abort guidance
- If the scan reveals lossy/truncation data: **STOP**. Fix the data (widen columns, clean
  invalid bytes) before converting; never force a non-superset change.
- If a conversion goes wrong: restore from the pre-change backup / flashback to the
  guaranteed restore point (backup-and-recovery skill `#pitr`). This is why the full
  backup + restore point in pre-flight is mandatory.
- Never change `NLS_NCHAR_CHARACTERSET` casually — NCHAR/NVARCHAR2 columns depend on it.

---

<a id="blocksize-storage"></a>
## 5. Block size / storage standard - TIER 3

**Anchor:** `#blocksize-storage` · **task-id:** `blocksize-storage`

### When it applies
Define the **standard `DB_BLOCK_SIZE`** and storage layout for the estate (or a new DB).
This is a **design decision made at CREATE DATABASE time** — the default block size cannot
be changed afterwards; you can only add tablespaces of a *non-default* block size backed
by a separate `DB_nK_CACHE_SIZE`. No standard automation — judgement call -> T3.

### Pre-flight checklist (plus universal list)
- [ ] Decide the standard `DB_BLOCK_SIZE` (8K is the near-universal default; 16K/32K for
      specific DW/LOB workloads; 2K/4K almost never). Decide once, fleet-wide.
- [ ] Decide bigfile vs smallfile default, ASM AU size alignment, ASSM, autoextend
      ceilings, and tablespace naming/standards.
- [ ] If multiple block sizes are genuinely required (rare — e.g. transporting a
      tablespace of a different block size), plan the `DB_nK_CACHE_SIZE` memory carve-out.
- [ ] Approval token. Gate: `require_approval_token provisioning blocksize-storage ...#blocksize-storage`.

### Assess (read-only, safe, via dba_ai_conn)
```sql
SHOW PARAMETER db_block_size;                              -- the immutable default
SELECT tablespace_name, block_size, bigfile, status FROM dba_tablespaces ORDER BY tablespace_name;
SELECT name, value FROM v$parameter WHERE name LIKE 'db_%k_cache_size';   -- non-default caches
SELECT * FROM v$sgainfo WHERE name LIKE '%Cache%';
```

### Execution (set at creation; or add a non-default-blocksize tablespace - token required)
> 19c and 23ai: identical. `DB_BLOCK_SIZE` is set in the pfile/spfile **before** CREATE
> DATABASE (§3); it cannot be altered later.
```sql
-- At CREATE DATABASE time (pfile), this is the standard:
-- db_block_size=8192
-- (smallfile default; bigfile only for very large, ASM-backed tablespaces)

-- ONLY if a non-default block size is genuinely required AFTER creation:
ALTER SYSTEM SET db_16k_cache_size=512M SCOPE=BOTH;       -- carve a 16K buffer cache
CREATE TABLESPACE xport_16k DATAFILE '+DATA' SIZE 1G BLOCKSIZE 16384;   -- needs the 16K cache
```
Standard tablespace creation/sizing for the estate (the day-to-day part lives in the
Space & Storage skill; the *standard* is defined here):
```sql
CREATE BIGFILE TABLESPACE appdata DATAFILE '+DATA' SIZE 10G AUTOEXTEND ON NEXT 1G MAXSIZE 2T
  EXTENT MANAGEMENT LOCAL AUTOALLOCATE SEGMENT SPACE MANAGEMENT AUTO;
```

### Verification
```sql
SHOW PARAMETER db_block_size;                              -- matches the standard at creation
SELECT tablespace_name, block_size FROM dba_tablespaces WHERE block_size <> (SELECT value FROM v$parameter WHERE name='db_block_size');
SELECT name, value FROM v$parameter WHERE name LIKE 'db_%k_cache_size' AND value <> '0';
```
- [ ] Default block size matches the documented standard; any non-default-blocksize
      tablespace has a matching cache configured.
- [ ] `log_event provisioning blocksize-storage T3 false ok block_size=8192 ...`.

### Rollback / abort guidance
- The **default `DB_BLOCK_SIZE` cannot be changed** after creation — the only "rollback"
  is to recreate the DB (§3) with the corrected value and migrate data (Data Pump). Decide
  carefully up front; this is why it is a design runbook, not an automated action.
- A non-default-blocksize tablespace can be dropped (`DROP TABLESPACE ... INCLUDING
  CONTENTS AND DATAFILES`) and its `DB_nK_CACHE_SIZE` reclaimed if added in error.

---

<a id="asm-dg-manage"></a>
## 6. ASM disk group management (add/drop disk, rebalance, drop DG) - TIER 3

**Anchor:** `#asm-dg-manage` · **task-id:** `asm-dg-manage`

### When it applies
Change an existing ASM disk group: **ADD/DROP disks**, change **rebalance power**, or
**DROP a disk group**. `asm_diskgroup.{sh,ps1}` automates only CREATE (T2, idempotent);
everything here moves or destroys storage and is **structural/destructive** -> T3.

### Pre-flight checklist (plus universal list)
- [ ] AS SYSASM on the local +ASM instance; `ORACLE_SID=+ASM`, GI home in PATH.
- [ ] For DROP DISK / DROP DISKGROUP: confirm what data lives there; for DROP DISKGROUP,
      confirm **nothing** uses it (no mounted DB files, no spfile, no OCR/voting).
- [ ] Enough free space across remaining disks to hold a dropped disk's contents
      (rebalance must complete) before dropping.
- [ ] Approval token. Gate: `require_approval_token provisioning asm-dg-manage ...#asm-dg-manage`.

### Assess (read-only, safe; AS SYSASM)
```sql
SELECT name, state, type, total_mb, free_mb, usable_file_mb FROM v$asm_diskgroup ORDER BY name;
SELECT g.name dg, d.path, d.mount_status, d.header_status, d.total_mb
  FROM v$asm_disk d JOIN v$asm_diskgroup g ON g.group_number=d.group_number ORDER BY g.name, d.path;
SELECT group_number, operation, state, power, est_minutes FROM v$asm_operation;   -- in-flight rebalance
```

### Execution (structural/destructive - token required; AS SYSASM)
> 19c and 23ai: identical syntax.
```sql
-- ADD disk(s) (rebalance starts automatically):
ALTER DISKGROUP DATA ADD DISK '/dev/oracleasm/disks/DISK3' REBALANCE POWER 4;

-- DROP a disk (data is rebalanced off it FIRST; wait for V$ASM_OPERATION to drain):
ALTER DISKGROUP DATA DROP DISK DISK2 REBALANCE POWER 4;
-- monitor: SELECT * FROM v$asm_operation;  -- do NOT remove the physical disk until DROP completes

-- Change rebalance power of a running operation:
ALTER DISKGROUP DATA REBALANCE POWER 8;

-- DROP an ENTIRE disk group (DESTROYS all its contents - last resort):
-- 1) confirm nothing uses it:
SELECT name FROM v$datafile;            -- (on the RDBMS side via dba_ai_conn) none should be in DATA being dropped
ALTER DISKGROUP DATA DISMOUNT;          -- if needed on other nodes
DROP DISKGROUP DATA INCLUDING CONTENTS;  -- irreversible
```
> Rebalance is online but I/O-intensive; pick POWER per the maintenance window. On Data
> Guard, apply the same storage change consistently to the standby's ASM.

### Verification
```sql
SELECT * FROM v$asm_operation;                       -- empty = rebalance complete
SELECT g.name, d.path, d.header_status FROM v$asm_disk d
  JOIN v$asm_diskgroup g ON g.group_number=d.group_number WHERE UPPER(g.name)='DATA';   -- expected disk set
SELECT name, state, total_mb, free_mb FROM v$asm_diskgroup WHERE UPPER(name)='DATA';
```
- [ ] Rebalance drained; disk membership and free space as intended.
- [ ] `log_event provisioning asm-dg-manage T3 false ok dg=DATA op=<add|drop|rebalance|dropdg> ...`.

### Rollback / abort guidance
- A running **DROP DISK** can be undone before completion with
  `ALTER DISKGROUP DATA UNDROP DISKS;` (only while the rebalance is still in progress).
- **DROP DISKGROUP ... INCLUDING CONTENTS is irreversible** — the only recovery is to
  recreate the group and restore the database files from backup (backup-and-recovery skill).
  This is why dropping a disk group is never automated.
- Never physically pull a disk before its `DROP DISK` rebalance completes — doing so can
  force the group offline and lose redundancy.

---

# Appendix: Escape hatches (TIER 3)

> The T1/T2 scripts deliberately REFUSE these and point here (print this runbook, exit
> `EX_APPROVAL`=6). Same rules: human operator, approval token, wallet-only secrets.

<a id="dblink-fixed-user-password"></a>
## A1. Fixed-user database link with an inline password - TIER 3

**Anchor:** `#dblink-fixed-user-password` · **task-id:** `dblink-create` (fixed-user escalation)

**When:** a NAMED (fixed-user) database link must use `CONNECT TO <user> IDENTIFIED BY
<pwd>` because the remote schema's credential is **not** in an Oracle Wallet / external
password store. `dblink.{sh,ps1}` refuses any inline password (it emits NO `IDENTIFIED BY`)
and points here. This is why the task's automation is "Partial".

**Why NOT automated:** an inline `IDENTIFIED BY` puts a remote password into SQL/argv/
dictionary. The sanctioned pattern is a **per-link wallet credential keyed to the USING
TNS alias** (no inline password). Only when that is impossible does an operator do this by
hand, knowingly.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand.
- [ ] You have confirmed the remote credential genuinely cannot live in the wallet.
- [ ] The link will be created in the correct schema/scope (private preferred over PUBLIC).

### Commands (copy-paste, run by a human; password typed interactively, never logged)
```sql
-- via dba_ai_conn (or the owning schema). Type the password at the prompt; do NOT echo it.
ACCEPT remote_pwd CHAR PROMPT 'Remote password (not echoed): ' HIDE
CREATE DATABASE LINK SALES_RPT_LINK
  CONNECT TO RPT_READER IDENTIFIED BY "&remote_pwd"
  USING 'SALESDB';
UNDEFINE remote_pwd
```
> 19c & 23ai: identical. **Strongly prefer** putting the credential in the wallet and
> using the T2 `dblink.sh create --mode NAMED` path instead.

### Rollback / abort
`DROP DATABASE LINK SALES_RPT_LINK;` (or the T2 `dblink.sh drop`). Rotate the remote
password if it may have been exposed.

---

<a id="drop-database"></a>
## A2. DROP DATABASE / delete database - TIER 3 (DESTRUCTIVE)

**Anchor:** `#drop-database` · **task-id:** `create-database-custom` / `create-cdb-dbca` (teardown)

**When:** decommission a database created by this skill (failed build cleanup, or
end-of-life). `create_*` scripts never delete; they point here.

**Why NOT automated:** `DROP DATABASE` / `dbca -deleteDatabase` **destroys all datafiles,
controlfiles, redo and the spfile** — irreversible.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand; the DB is truly being decommissioned.
- [ ] **Final backup** taken and verified (backup-and-recovery skill) if any data matters.
- [ ] No dependents (links, Data Guard standby, app connections, scheduler jobs).
- [ ] DBID/SID recorded; correct `ORACLE_SID` triple-checked.

### Commands (copy-paste, run by a human)
```bash
# DBCA-created DB - the clean path:
dbca -silent -deleteDatabase -sourceDB ORCL -sysDBAUserName SYS   # SYS pwd from wallet/STDIN, never argv
```
```sql
-- Manual path (AS SYSDBA):
STARTUP MOUNT RESTRICT EXCLUSIVE;
DROP DATABASE;            -- removes all files known to the controlfile; irreversible
```
Then remove the oratab entry, listener static reg, the `dba_ai_conn` definition, and any
leftover OS files / ASM files (`asmcmd rm`) for that DB.
> 19c & 23ai: identical.

### Rollback / abort
None after `DROP DATABASE`. Recovery is only from the pre-drop backup (a full restore to
a new instance). This is why the final verified backup in pre-flight is mandatory.

---

<a id="pdb-drop"></a>
## A3. Drop PDB - TIER 3 (DESTRUCTIVE)

**Anchor:** `#pdb-drop` · **task-id:** `pdb-create` (teardown)

**When:** remove a pluggable database. `pdb_create.{sh,ps1}` only creates/converges; it
never drops. 

**Why NOT automated:** `DROP PLUGGABLE DATABASE ... INCLUDING DATAFILES` destroys the
PDB's data irreversibly.

### Pre-flight checklist (plus universal list)
- [ ] Approval token / change ticket in hand; correct CDB root + PDB name.
- [ ] Final backup / unplug archive if the PDB may be needed again.
- [ ] No app connections / saved-state dependence.

### Commands (copy-paste, run by a human; AS SYSDBA in CDB$ROOT)
```sql
ALTER PLUGGABLE DATABASE PDB1 CLOSE IMMEDIATE;
-- Reversible alternative: UNPLUG to an archive instead of dropping:
-- ALTER PLUGGABLE DATABASE PDB1 UNPLUG INTO '/u02/unplug/pdb1.pdb';
DROP PLUGGABLE DATABASE PDB1 INCLUDING DATAFILES;     -- irreversible
```
> 19c & 23ai: identical. Prefer **UNPLUG** (keeps a portable archive) over DROP when there
> is any chance the PDB is needed again.

### Rollback / abort
None after `INCLUDING DATAFILES`. If you unplugged instead, re-plug with
`CREATE PLUGGABLE DATABASE ... USING '/u02/unplug/pdb1.pdb'`. Otherwise restore from backup.

---

## Cross-references & escalation

- **T1/T2 provisioning tasks** (PDB create, listener/tns/sqlnet, spfile params, fleet
  baseline check/apply, directory objects, default tablespaces, dblinks, ASM create,
  DBCA create) live in `scripts/` and `sql/` and self-execute at T2 with `--dry-run`
  default. Those are the building blocks; keep them green.
- **RDBMS/Grid patching & upgrades** belong to the **Patching & Upgrades skill**;
  installation here is binaries-only.
- **Network encryption / TLS / wallet management** beyond placing a listener/alias belong
  to the **Security skill**. **ASM space monitoring** is the **Space & Storage skill**.
- **Version deltas (19c vs 23ai)** noted inline are consolidated in
  `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is asked to "just install / create / drop," the correct response is to print
  the relevant section, log `outcome=blocked code=6`, and wait for a human with a token.
