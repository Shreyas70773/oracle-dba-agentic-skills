# Patching & Upgrades — Tier-3 runbooks (PRINT-only, human-driven)

These runbooks are the **destructive / structural / HA / upgrade** half of this skill.
They follow `_common/SKILL.md` section 5 (autonomy policy) and `conventions.md` section 8
verbatim:

> **Tier 3 NEVER self-executes.** An automated agent's only sanctioned action is to PRINT
> the relevant section and stop with `ERR_APPROVAL` (6) until a human supplies a real change
> ticket/token (`--token <TICKET>` or `ODB_APPROVAL_TOKEN=<TICKET>`; placeholders such as
> empty / `TODO` / `CHANGE_ME` / `none` are rejected). The commands below are copy-pasteable
> by a human operator after the pre-flight checklist passes. **When in doubt, runbook.**

Conventions used throughout:

- **Approval gate.** Every section is gated by `require_approval_token` /
  `Require-ApprovalToken`. Supply a real change ticket; the token value is never logged.
- **SYSDBA note.** Where a step needs `SYSDBA` (e.g. `STARTUP MOUNT`, `SHUTDOWN`,
  `DBMS_DST.*UPGRADE`, `catupgrd`), that connection is **supplied interactively by the
  operator** — it is never the default and never auto-executed. The wallet-backed
  `dba_ai_conn` (least-privilege DBA) is used for all read-only pre-flight/verification.
- **Pre-flight** links the read-only SQL diagnostics in `sql/` (run via SQLcl `dba_ai_conn`).
- **Verification** runs `@sql/post_change_verify.sql` and checks its KEYVAL summary
  (`invalid_components=0`, `sqlpatch_failures=0`, expected `db_version`).
- **Rollback** is stated explicitly for every section (restore point / `datapatch -rollback`
  / `opatch rollback` / `opatchauto rollback` / AutoUpgrade restore).
- 19c **and** 23ai commands are given where they differ; see `references/version-notes.md`.
- `<PLACEHOLDERS>` (uppercase, angle-bracketed) are operator-supplied. Never paste secrets.

> Always anchor the window with a **guaranteed restore point** first:
> `backup-and-recovery/scripts/restore_point.sh create <RP_NAME> --execute`
> (or `os_patch_coordination.sh quiesce --execute`, which creates one). The restore point
> is the universal FLASHBACK backout for every runbook below.

---

## #ru-apply — Apply a Release Update (RU) binary patch (single instance)

**Tier 3 — destructive (modifies ORACLE_HOME binaries). Token required.**
This is the BINARY apply that precedes `datapatch`. The read-only conflict/space analysis
is automated at `scripts/opatch_prereq_check.sh --execute` (T2) and produces the GO/NO-GO
verdict. The SQL reconcile (`datapatch`) is the separate T2 step
`scripts/datapatch_apply.sh --execute`.

### Pre-flight checklist
- [ ] Change ticket approved; maintenance window agreed; users notified.
- [ ] `scripts/opatch_prereq_check.sh --execute` returns **GO** (no conflicts, enough space).
- [ ] `@sql/patch_readiness.sql` reviewed: `log_mode=ARCHIVELOG`, `grp_count>=1`
      (guaranteed restore point exists), a recent RMAN backup exists, `invalid_objects`
      baseline recorded, all target PDBs `READ WRITE`.
- [ ] OPatch in the home meets the RU README minimum (see version-notes §1).
- [ ] Patch zip unzipped to `<PATCH_DIR>` (the dir containing the patch-id subdir).

### Apply (run as the patch owner OS user; identical verbs on 19c and 23ai)
```
# 0) Anchor backout
backup-and-recovery/scripts/restore_point.sh create RU_<DATE> --execute

# 1) Stop services on this home (single instance, non-Grid):
sqlplus / as sysdba        # SYSDBA supplied interactively
  SQL> SHUTDOWN IMMEDIATE
  SQL> EXIT
lsnrctl stop <LISTENER>
# (Grid-managed home: srvctl stop database -d <DB_UNIQUE_NAME> -o immediate)

# 2) Apply the RU binaries:
cd <PATCH_DIR>/<PATCH_ID>
$ORACLE_HOME/OPatch/opatch apply

# 3) Restart and reconcile the SQL registry:
sqlplus / as sysdba
  SQL> STARTUP
  SQL> ALTER PLUGGABLE DATABASE ALL OPEN;   -- CDB
  SQL> EXIT
lsnrctl start <LISTENER>
$ORACLE_HOME/OPatch/datapatch -verbose
# (or run the guarded wrapper: scripts/datapatch_apply.sh --execute)
```

### Diagnostics
- `$ORACLE_HOME/OPatch/opatch lsinventory` — confirm the RU is listed.
- `V$INSTANCE.version_full`, `DBA_REGISTRY_SQLPATCH`, `DBA_REGISTRY` status.
- OPatch logs under `$ORACLE_HOME/cfgtoollogs/opatch/`.

### Verification
`@sql/post_change_verify.sql` — require `invalid_components=0`, `sqlpatch_failures=0`,
`db_version` = the RU's target. Run `utlrp` if `invalid_objects` > baseline.

### Rollback
- SQL only: `$ORACLE_HOME/OPatch/datapatch -rollback <PATCH_ID> -verbose` (see `#patch-rollback`).
- Binaries: stop services, `cd <PATCH_DIR>/<PATCH_ID>; $ORACLE_HOME/OPatch/opatch rollback -id <PATCH_ID>`, restart, `datapatch -verbose`.
- Catastrophic: `FLASHBACK DATABASE TO RESTORE POINT RU_<DATE>;` (recovery is T3 — see
  `backup-and-recovery/references/runbooks.md#pitr`).

---

## #gi-patch — Grid Infrastructure / RAC home patching (opatchauto)

**Tier 3 — destructive, root-run, cluster-wide. Token required.**
GI patching is automated by Oracle's `opatchauto` (runs as root, stops/starts the stack and
applies GI + RDBMS in one flow). The conflict/space pre-analysis can reuse
`scripts/opatch_prereq_check.sh` by pointing `ODB_ORACLE_HOME=<GI_HOME>`.

### Pre-flight checklist
- [ ] Change ticket approved; for rolling, see `#rolling-patch-rac` instead.
- [ ] `crsctl check cluster -all` healthy; `srvctl status database -d <DB_UNIQUE_NAME>` known.
- [ ] `ODB_ORACLE_HOME=<GI_HOME> scripts/opatch_prereq_check.sh --execute` returns GO.
- [ ] OPatch/opatchauto in the GI home meets the RU README minimum (version-notes §1, §7).
- [ ] Guaranteed restore point created; RMAN backup current.

### Apply (root; identical verbs 19c and 23ai — binary version differs per release)
```
# As root, patch GI + the RDBMS homes it manages, one node:
<GI_HOME>/OPatch/opatchauto apply <PATCH_DIR>/<PATCH_ID> -oh <GI_HOME>
# Multiple homes:
<GI_HOME>/OPatch/opatchauto apply <PATCH_DIR>/<PATCH_ID> -oh <GI_HOME>,<RDBMS_HOME>

# Manual stage equivalent (if not using opatchauto):
<GI_HOME>/crs/install/rootcrs.pl -prepatch
<GI_HOME>/OPatch/opatch apply -oh <GI_HOME> -local
<GI_HOME>/crs/install/rootcrs.pl -postpatch
```
Then reconcile SQL: `$ORACLE_HOME/OPatch/datapatch -verbose`.

### Diagnostics
- `<GI_HOME>/OPatch/opatchauto lspatches` and `opatch lsinventory -oh <GI_HOME>`.
- `crsctl stat res -t` (resources back ONLINE), `srvctl status database`.
- opatchauto logs under `<GI_HOME>/cfgtoollogs/opatchauto/`.

### Verification
`crsctl check cluster -all`; `@sql/post_change_verify.sql` (registry/objects clean,
expected version).

### Rollback
- `<GI_HOME>/OPatch/opatchauto rollback <PATCH_DIR>/<PATCH_ID> -oh <GI_HOME>`.
- SQL: `datapatch -rollback <PATCH_ID> -verbose` (`#patch-rollback`).
- Node-level catastrophic: FLASHBACK to the restore point, or restore the GI home from the
  pre-patch backup taken by opatchauto.

---

## #rolling-patch-rac — Rolling RU on RAC (zero/near-zero downtime)

**Tier 3 — HA, node-by-node, structural. Token required.**
Applies the RU one node at a time so the database stays available on the other nodes.
Only RAC-rolling-installable patches qualify (check the README / `opatch query -all`).

### Pre-flight checklist
- [ ] Patch is **rolling-installable** (README states "Rolling RAC: yes").
- [ ] `crsctl check cluster -all` healthy on all nodes; services relocatable.
- [ ] `scripts/opatch_prereq_check.sh --execute` GO on each node's home.
- [ ] Guaranteed restore point + current RMAN backup. Window agreed.

### Apply (repeat per node; drain services off the node first)
```
# Per node N (root), opatchauto handles the rolling stop/apply/start of that node:
<GI_HOME>/OPatch/opatchauto apply <PATCH_DIR>/<PATCH_ID> -oh <GI_HOME>,<RDBMS_HOME>
# Wait for node N resources ONLINE before moving to node N+1:
crsctl stat res -t
```
After the LAST node is patched and rejoined, reconcile SQL ONCE (cluster-wide):
```
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Diagnostics
- `opatch lsinventory` per node — all nodes must show the same RU before datapatch.
- `gv$instance` (all instances UP), `srvctl status service -d <DB_UNIQUE_NAME>`.

### Verification
`gv$instance` all OPEN; `@sql/post_change_verify.sql` clean; services on preferred nodes.

### Rollback
- Roll back node-by-node: `opatchauto rollback ... -oh <GI_HOME>,<RDBMS_HOME>` per node,
  then `datapatch -rollback <PATCH_ID> -verbose` once.
- If a mixed-binary state hangs: stop the partially-patched node, restore its home from the
  opatchauto backup, rejoin. FLASHBACK is the last resort (whole-DB, not per-node).

---

## #standby-first-patch — Data Guard standby-first / DG-based patching

**Tier 3 — HA, switchover, structural. Token required.**
Patch the standby home first, switch over, then patch the old primary — minimizing primary
downtime. The SQL readiness half is automated read-only at `@sql/dg_patch_readiness.sql`;
the `dgmgrl` half is host-only and lives here.

### Pre-flight checklist
- [ ] `@sql/dg_patch_readiness.sql` on BOTH primary and standby:
      `archive_gaps=0`, `apply_lag_seconds` near 0, `mrp_running=YES` on standby,
      `switchover_status=TO_STANDBY`/`TO_PRIMARY` as expected, no `unrecoverable_change#`.
- [ ] `dgmgrl> SHOW CONFIGURATION` = SUCCESS; `VALIDATE DATABASE <standby>` clean.
- [ ] Guaranteed restore points on BOTH databases; RMAN current. Window agreed.

### Apply (19c and 23ai identical dgmgrl/opatch verbs)
```
# 1) Defer apply, stop standby DB, patch the STANDBY home (use #ru-apply / #gi-patch steps).
dgmgrl /
  DGMGRL> EDIT DATABASE <standby> SET STATE='APPLY-OFF';
srvctl stop database -d <STANDBY_UNIQUE>           # or SHUTDOWN IMMEDIATE (SYSDBA, interactive)
# ... opatch apply on the standby home ...
srvctl start database -d <STANDBY_UNIQUE> -o mount
dgmgrl /
  DGMGRL> EDIT DATABASE <standby> SET STATE='APPLY-ON';
  DGMGRL> SHOW CONFIGURATION;                       -- wait until SUCCESS, lag ~ 0

# 2) Switch over to the patched standby:
dgmgrl /
  DGMGRL> VALIDATE DATABASE <standby>;
  DGMGRL> SWITCHOVER TO <standby>;

# 3) Patch the OLD primary (now standby) using the same #ru-apply / #gi-patch steps.
# 4) Reconcile SQL on the (new) primary once it is patched and OPEN:
$ORACLE_HOME/OPatch/datapatch -verbose
# 5) Optionally switch back: dgmgrl> SWITCHOVER TO <original_primary>;
```

### Diagnostics
- `dgmgrl> SHOW CONFIGURATION VERBOSE`, `SHOW DATABASE <db> 'StatusReport'`.
- `@sql/dg_patch_readiness.sql` (gaps/lag), `V$DATAGUARD_STATS`.

### Verification
`dgmgrl> SHOW CONFIGURATION` = SUCCESS, both roles correct; `@sql/post_change_verify.sql`
on the primary; apply lag returns to ~0.

### Rollback
- Before switchover: re-enable apply, roll back the standby home (`opatch rollback`), resync.
- After switchover trouble: `SWITCHOVER` back to the original primary (still on old binaries).
- Catastrophic: FLASHBACK each database to its restore point; reinstate via
  `dgmgrl> REINSTATE DATABASE`.

---

## #dst-apply — DST time-zone UPGRADE (rewrites TSTZ data)

**Tier 3 — destructive (rewrites TIMESTAMP WITH TIME ZONE data). Token required.**
The read-only/reversible PREPARE analysis is the T2 step `scripts/dst_prepare.sh --execute`
(+ `sql/dst_prepare.sql`). This section is the UPGRADE phase that actually modifies TSTZ
columns. SYSDBA is supplied interactively for `DBMS_DST.*_UPGRADE`.

### Pre-flight checklist
- [ ] `scripts/dst_prepare.sh --execute` ran; `@sql/dst_status.sql` shows
      `dst_prepare_verdict=READY` (zero error rows) for the target version.
- [ ] Guaranteed restore point created; RMAN current. App owners aware TSTZ data changes.
- [ ] No other PREPARE/UPGRADE window open (`DATABASE_PROPERTIES.DST_UPGRADE_STATE`).

### Apply (identical on 19c and 23ai; target version from version-notes §4)
```
sqlplus / as sysdba        # SYSDBA supplied interactively
  SQL> SHUTDOWN IMMEDIATE
  SQL> STARTUP UPGRADE       -- (or keep open; UPGRADE_DATABASE works online for many cases)
  SQL> SET SERVEROUTPUT ON
  SQL> DECLARE n PLS_INTEGER; f PLS_INTEGER; BEGIN
         DBMS_DST.BEGIN_UPGRADE(<TARGET_DST>);
       END;
       /
  SQL> -- For each PDB/container, with the DB OPEN normally:
  SQL> ALTER SESSION SET CONTAINER=<PDB>;
  SQL> DECLARE n PLS_INTEGER; f PLS_INTEGER; BEGIN
         DBMS_DST.UPGRADE_DATABASE(num_of_failures => f);
         DBMS_DST.END_UPGRADE(num_of_failures => n);
       END;
       /
  SQL> SELECT * FROM v$timezone_file;   -- confirm new version
```

### Diagnostics
- `SELECT property_value FROM database_properties WHERE property_name='DST_UPGRADE_STATE';`
- `sys.dst$error_table` (rows that failed conversion), `V$TIMEZONE_FILE`.

### Verification
`V$TIMEZONE_FILE.version = <TARGET_DST>`; `DST_UPGRADE_STATE='NONE'`;
`@sql/post_change_verify.sql` shows the matching TZ file version.

### Rollback
- DST upgrade is **not directly reversible** once committed; the documented backout is
  `FLASHBACK DATABASE TO RESTORE POINT <RP_NAME>;` (T3 recovery —
  `backup-and-recovery/references/runbooks.md#pitr`).
- If still mid-window with failures, `DBMS_DST.END_UPGRADE` and re-evaluate before commit.

---

## #os-patch — OS patch / host reboot coordination (SYSDBA stop/start)

**Tier 3 — service outage (full-instance SHUTDOWN/STARTUP). Token required.**
The reversible orchestration (restore-point anchor + Grid-managed `srvctl` stop/start +
readiness report) is the T2 script `scripts/os_patch_coordination.sh quiesce|resume|status`.
That script **does not auto-execute a SYSDBA `SHUTDOWN`/`STARTUP`**; when only the
`sqlplus / as sysdba` path is available it gates on `require_approval_token` and points
here. The OS patch + reboot itself is the sysadmin's action.

### Pre-flight checklist
- [ ] `scripts/os_patch_coordination.sh status` reviewed (DB/listener/Grid state + readiness).
- [ ] Guaranteed restore point exists (the `quiesce` step creates it). RMAN current.
- [ ] Window agreed with the OS team; non-Grid host => SYSDBA stop/start authorised by ticket.

### Quiesce (SYSDBA supplied interactively; identical 19c/23ai)
```
# Preferred (Grid-managed): the T2 script self-runs this on --execute.
srvctl stop database -d <DB_UNIQUE_NAME> -o immediate
srvctl stop listener  -l <LISTENER>

# Non-Grid (SYSDBA, interactive — NOT auto-executed):
sqlplus / as sysdba
  SQL> SHUTDOWN IMMEDIATE
  SQL> EXIT
lsnrctl stop <LISTENER>
# Confirm DOWN before handing the host to the OS team:
#   the T2 quiesce postcheck asserts the instance is no longer reachable as OPEN.
```
**=> Hand the host to the OS team for patch + reboot. Backout anchor = the restore point.**

### Resume (after OS work; SYSDBA interactive on non-Grid)
```
srvctl start listener -l <LISTENER>
srvctl start database -d <DB_UNIQUE_NAME>
# Non-Grid:
lsnrctl start <LISTENER>
sqlplus / as sysdba
  SQL> STARTUP
  SQL> ALTER PLUGGABLE DATABASE ALL OPEN;
  SQL> EXIT
# Then: scripts/os_patch_coordination.sh resume --execute  (verifies OPEN + readiness)
```

### Verification
`@sql/patch_readiness.sql` / `@sql/post_change_verify.sql`: DB `OPEN READ WRITE`, PDBs open,
listener registered.

### Rollback
- If the host fails to come back clean: `FLASHBACK DATABASE TO RESTORE POINT <RP_NAME>` is
  the DB-side backout (T3 recovery). The OS-side rollback is the sysadmin's snapshot/restore.
- Drop the restore point only after sign-off:
  `backup-and-recovery/scripts/restore_point.sh drop --name <RP_NAME> --confirm-drop --execute`.

---

## #autoupgrade — AutoUpgrade DEPLOY (the actual upgrade)

**Tier 3 — irreversible in-place upgrade with downtime. Token required.**
`analyze` and `fixups` are the T2 self-executing modes (`scripts/autoupgrade_analyze.sh
--execute --mode analyze|fixups`). `deploy`/`upgrade` are runbook-only and refused by the
script. Always use the **TARGET (newer) home's** `autoupgrade.jar` (version-notes §2).

### Pre-flight checklist
- [ ] `scripts/autoupgrade_analyze.sh --execute --mode analyze` ran with **no ERROR/FATAL**.
- [ ] `--mode fixups` applied; `@sql/upgrade_readiness.sql` clean
      (`invalid_components=0`, TZ target `>=` source, deprecated params resolved).
- [ ] Guaranteed restore point + RMAN backup. `upg1.restoration=yes` in the config so
      AutoUpgrade creates its own GRP. Window agreed.

### Deploy (run from the TARGET 23ai home's jar)
```
# Config generated by the analyze wrapper at <AU_CONFIG>; java from the TARGET home:
<TARGET_HOME>/jdk/bin/java -jar <TARGET_HOME>/rdbms/admin/autoupgrade.jar \
    -config <AU_CONFIG> -mode deploy
# Monitor the interactive console:
#   upg> lsj            (list jobs)
#   upg> status -job <N>
```
`deploy` runs prefixups -> upgrade -> postfixups -> postchecks automatically.

### Diagnostics
- AutoUpgrade logs under `global.autoupg_log_dir` (`.../<sid>/<jobid>/`), `status.json`.
- `upg> status`, `upg> errors -job <N>`.

### Verification
`@sql/post_change_verify.sql`: `db_version` = 23ai target, `invalid_components=0`,
`sqlpatch_failures=0`. `SELECT comp_name,status FROM dba_registry;` all VALID.

### Rollback
- During/after deploy, AutoUpgrade provides restore:
  `java -jar autoupgrade.jar -config <AU_CONFIG> -mode restore`
  (uses the GRP it created when `restoration=yes`).
- Manual equivalent: `FLASHBACK DATABASE TO RESTORE POINT <AU_GRP>;` then OPEN RESETLOGS
  from the SOURCE home (T3 recovery — `backup-and-recovery/references/runbooks.md#pitr`).

---

## #upgrade-19c-23ai — Manual database upgrade 19c -> 23ai

**Tier 3 — irreversible in-place upgrade. Token required.**
Use `#autoupgrade` (the supported default). This section documents the manual
`dbupgrade`/`catctl.pl` path for cases AutoUpgrade cannot drive.

### Pre-flight checklist
- [ ] `@sql/upgrade_readiness.sql` clean; preupgrade fixups applied
      (`@$TARGET_HOME/rdbms/admin/preupgrade_fixups.sql` from the generated package).
- [ ] Guaranteed restore point + RMAN backup. SYSTEM/SYSAUX/UNDO/TEMP headroom confirmed.
- [ ] `<TARGET_HOME>` (23ai) installed; listener/oratab entries prepared.

### Upgrade (SYSDBA interactive; run under the TARGET 23ai home environment)
```
# 1) Pre-upgrade analysis from the target home:
$TARGET_HOME/jdk/bin/java -jar $TARGET_HOME/rdbms/admin/preupgrade.jar TEXT DIR <DIR>
# apply preupgrade_fixups.sql (SYSDBA) in the SOURCE before stopping.

# 2) Stop in source home, start UPGRADE in target home:
# (source) sqlplus / as sysdba -> SHUTDOWN IMMEDIATE
# switch ORACLE_HOME=<TARGET_HOME>; update oratab/listener
sqlplus / as sysdba
  SQL> STARTUP UPGRADE
  SQL> ALTER PLUGGABLE DATABASE ALL OPEN UPGRADE;   -- CDB
  SQL> EXIT

# 3) Run the parallel upgrade driver:
cd $TARGET_HOME/rdbms/admin
$TARGET_HOME/perl/bin/perl catctl.pl -n 4 catupgrd.sql
# (or: $TARGET_HOME/bin/dbupgrade -n 4)

# 4) Post-upgrade:
sqlplus / as sysdba
  SQL> STARTUP
  SQL> @$TARGET_HOME/rdbms/admin/utlrp.sql
  SQL> @$TARGET_HOME/rdbms/admin/postupgrade_fixups.sql
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Diagnostics
- `catupgrd*.log` / `upg_summary.log` under `<DIR>`; `dba_registry` component status.
- `DBA_REGISTRY_HISTORY`, `V$INSTANCE.version_full`.

### Verification
`@sql/post_change_verify.sql`: `db_version` = 23ai, `invalid_components=0`,
`invalid_objects` reduced to baseline after `utlrp`.

### Rollback
- `FLASHBACK DATABASE TO RESTORE POINT <RP_NAME>;` then OPEN RESETLOGS from the SOURCE 19c
  home; revert oratab/listener (T3 recovery — `backup-and-recovery/references/runbooks.md#pitr`).

---

## #fpp — Fleet Patching & Provisioning (rhpctl) provisioning / patch ops

**Tier 3 — structural provisioning / out-of-place move. Token required.**
The read-only inventory/query half is automated at `scripts/checks/fpp_query.sh` (T1/T2);
the provisioning and `move` (patch-by-switch) operations are here.

### Pre-flight checklist
- [ ] `scripts/checks/fpp_query.sh` reviewed: RHP server reachable, target image present.
- [ ] `rhpctl query image` shows the patched gold image; working copies inventoried.
- [ ] Guaranteed restore point + RMAN backup. Window agreed.

### Patch by out-of-place move (identical verbs 19c/23ai; binary version per release)
```
# 1) Create a working copy from the patched gold image:
rhpctl add workingcopy -workingcopy <WC_NEW> -image <PATCHED_IMAGE> \
    -oraclebase <ORACLE_BASE> -path <NEW_HOME_PATH>

# 2) Move the database/GI to the new (patched) home:
rhpctl move database -sourcehome <OLD_HOME> -destwc <WC_NEW> -dbname <DB_UNIQUE_NAME>
# GI: rhpctl move gihome -sourcewc <WC_OLD> -destwc <WC_NEW>

# 3) Reconcile SQL after the move:
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Diagnostics
- `rhpctl query workingcopy -workingcopy <WC_NEW>`, `rhpctl query series`/`query image`.
- RHP logs on the RHP server; `crsctl stat res -t`.

### Verification
`rhpctl query database -dbname <DB_UNIQUE_NAME>` points at `<WC_NEW>`;
`@sql/post_change_verify.sql` clean.

### Rollback
- Move back: `rhpctl move database -sourcehome <NEW_HOME> -destwc <WC_OLD> -dbname <DB_UNIQUE_NAME>`
  (the old home/working copy is retained — out-of-place is the rollback).
- SQL: `datapatch -rollback <PATCH_ID> -verbose` (`#patch-rollback`).
- Catastrophic: FLASHBACK to the restore point.

---

## #patch-conflict — Patch conflict resolution (merge / napply / superset)

**Tier 3 — destructive binary operation. Token required.**
The conflict DETECTION is automated read-only at `scripts/checks/patch_conflict_check.sh`.
Resolving a real conflict (rolling back the conflicting patch, requesting/applying a merge
or superseding patch, or `napply`) is here.

### Pre-flight checklist
- [ ] `scripts/checks/patch_conflict_check.sh` identified the conflicting patch id(s).
- [ ] Merge / superset patch obtained from My Oracle Support (if that is the resolution).
- [ ] Guaranteed restore point + RMAN backup. Services can be stopped in the window.

### Resolve (identical verbs 19c/23ai)
```
# Option A — roll back the conflicting one-off, then apply the RU:
$ORACLE_HOME/OPatch/opatch rollback -id <CONFLICTING_PATCH_ID>
cd <PATCH_DIR>/<PATCH_ID>; $ORACLE_HOME/OPatch/opatch apply

# Option B — apply a MERGE / superseding patch:
cd <MERGE_PATCH_DIR>/<MERGE_ID>; $ORACLE_HOME/OPatch/opatch apply

# Option C — napply multiple compatible one-offs at once:
$ORACLE_HOME/OPatch/opatch napply <PATCH_DIR> -id <ID1>,<ID2> -skip_subset -skip_duplicate

# Reconcile SQL after any of the above:
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Diagnostics
- `opatch prereq CheckConflictAgainstOHWithDetail -ph <PATCH_DIR>/<PATCH_ID>`.
- `opatch lsinventory -detail`; OPatch logs under `cfgtoollogs/opatch/`.

### Verification
`opatch prereq CheckConflictAgainstOHWithDetail` reports **no conflict**;
`opatch lsinventory` lists the intended set; `@sql/post_change_verify.sql` clean.

### Rollback
- `opatch rollback -id <APPLIED_ID>` to undo a just-applied patch; `datapatch -rollback`.
- Catastrophic: FLASHBACK to the restore point.

---

## #patch-rollback — Patch rollback (datapatch -rollback / opatch rollback)

**Tier 3 — destructive backout of an applied patch. Token required.**
This is the documented backout for `scripts/datapatch_apply.sh` / `#ru-apply` / `#gi-patch`
/ `#fpp` / `#patch-conflict`. The SQL-only rollback is the reversible half; the binary
rollback and FLASHBACK fallback are here.

### Pre-flight checklist
- [ ] Identify the `<PATCH_ID>` to roll back: `@sql/post_change_verify.sql` /
      `DBA_REGISTRY_SQLPATCH` (latest `action='APPLY'` rows), `opatch lsinventory`.
- [ ] Confirm whether SQL-only (datapatch) backout suffices, or the binaries must be
      rolled back too.
- [ ] Guaranteed restore point still exists (for the FLASHBACK fallback).

### Roll back (identical verbs 19c/23ai)
```
# 1) SQL registry rollback (reverses the in-DB SQL changes; reversible, in-window):
$ORACLE_HOME/OPatch/datapatch -rollback <PATCH_ID> -verbose
# then verify:
sqlplus -s / as sysdba @<...>/sql/post_change_verify.sql   # or via dba_ai_conn

# 2) Binary rollback (if reverting the home too) — stop services first:
srvctl stop database -d <DB_UNIQUE_NAME> -o immediate    # or SYSDBA SHUTDOWN (interactive)
cd <PATCH_DIR>/<PATCH_ID>
$ORACLE_HOME/OPatch/opatch rollback -id <PATCH_ID>        # GI: opatchauto rollback ...
srvctl start database -d <DB_UNIQUE_NAME>                 # or SYSDBA STARTUP (interactive)
$ORACLE_HOME/OPatch/datapatch -verbose                   # reconcile to the rolled-back home

# 3) Last resort if the registry cannot be reconciled:
sqlplus / as sysdba
  SQL> FLASHBACK DATABASE TO RESTORE POINT <RP_NAME>;     # T3 recovery
```

### Diagnostics
- `DBA_REGISTRY_SQLPATCH` (rows now `action='ROLLBACK'`), `opatch lsinventory`.
- datapatch logs under `$ORACLE_HOME/cfgtoollogs/sqlpatch/`.

### Verification
`@sql/post_change_verify.sql`: `sqlpatch_failures=0`, `invalid_components=0`, the rolled-back
patch no longer listed as applied; `db_version`/inventory reflect the intended state.

### Rollback (of the rollback)
- Re-apply with `#ru-apply` / `datapatch -verbose`, or FLASHBACK to a restore point taken
  before the rollback.

---

## #xversion-migration — Cross-version / out-of-place migration

**Tier 3 — structural one-shot migration. Token required.**
For cases where an in-place upgrade is not viable (different platform, major version jump,
consolidation): migrate to a new patched/upgraded home via Data Pump or transportable
tablespaces / PDB unplug-plug, then reconcile.

### Pre-flight checklist
- [ ] Source and target versions/charsets confirmed (`@sql/upgrade_readiness.sql`:
      `NLS_CHARACTERSET`, `tz_file_version`, `cdb` flag).
- [ ] Target 23ai home/CDB provisioned and patched. Storage/space confirmed.
- [ ] Logical or physical export taken; guaranteed restore point on source.

### Migrate (choose the path that fits; identical tooling 19c/23ai)
```
# Path A — Data Pump (cross-version, cross-platform safe):
#   (source) expdp \"/ as sysdba\" full=y directory=<DIR> dumpfile=mig_%U.dmp parallel=4
#   (target) impdp \"/ as sysdba\" full=y directory=<DIR> dumpfile=mig_%U.dmp parallel=4 \
#            ... (see backup-and-recovery datapump runbooks for exact options)

# Path B — PDB unplug/plug (same endianness, 19c CDB -> 23ai CDB):
# (source) ALTER PLUGGABLE DATABASE <PDB> UNPLUG INTO '<PDB>.xml';
# (target) CREATE PLUGGABLE DATABASE <PDB> USING '<PDB>.xml' COPY;
#          ALTER PLUGGABLE DATABASE <PDB> OPEN UPGRADE;   -- if a version jump
#          @$ORACLE_HOME/rdbms/admin/catupgrd ... (or AutoUpgrade -mode deploy on the PDB)
$ORACLE_HOME/OPatch/datapatch -verbose
```

### Diagnostics
- Data Pump: `DBA_DATAPUMP_JOBS`, the impdp log. PDB plug: `PDB_PLUG_IN_VIOLATIONS`.
- `dba_registry` component status on the target; `@sql/post_change_verify.sql`.

### Verification
`@sql/post_change_verify.sql` on the target: expected `db_version`, `invalid_components=0`,
`sqlpatch_failures=0`; row-count / object spot-checks vs source.

### Rollback
- Migration is non-destructive to the SOURCE — the source database is left intact; backing
  out means simply directing clients back to the source.
- On the target, drop the migrated PDB / schema and retry. FLASHBACK the source to its
  restore point only if the source was modified.
