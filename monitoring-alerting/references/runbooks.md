# Monitoring & Alerting — Tier-3 runbooks (PLAN-ONLY, human-gated)

These runbooks **PRINT** exact, copy-pasteable commands for a human operator. They are
the deep diagnostic/remediation paths the read-only (T1) monitors escalate to. They are
**Tier-3**: destructive / recovery / HA / structural. They **NEVER self-execute**.

Hard rules (from `_common/references/conventions.md` sections 6–8):
- No script in this skill runs any command in this file automatically.
- Every action below is gated by `require_approval_token <skill> <task> <runbook_path> [token]`
  / `Require-ApprovalToken`. The operator must supply a real change ticket via
  `--token <TICKET>` or `ODB_APPROVAL_TOKEN=<TICKET>`. Placeholders are rejected.
- SYSDBA is a T3 exception: only as explicitly stated below, supplied interactively by the
  operator — never the default, never auto.
- Secrets resolve from the Oracle Wallet / OS authentication. Never plaintext, never on argv.
- All commands run on Oracle **19c and 23ai** EE unless a per-version note says otherwise.
- "When in doubt, runbook." Stop and escalate to a human rather than improvising.

Approval-gate snippet to put in front of ANY action below (operator runs this; if it
returns non-zero the action is blocked and this runbook is printed instead):

```bash
. "$(dirname "$0")/../../_common/scripts/lib.sh"
require_approval_token monitoring <task-id> "references/runbooks.md#<anchor>" "$ODB_APPROVAL_TOKEN" \
  || exit "$EX_APPROVAL"
```
```powershell
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
if ((Require-ApprovalToken -Skill monitoring -Task <task-id> `
      -RunbookPath 'references/runbooks.md#<anchor>' -Token $env:ODB_APPROVAL_TOKEN) -ne 0) { exit $script:EX_APPROVAL }
```

---

## <a id="dg-lag-deep"></a>dg-lag-deep — Data Guard apply/transport lag deep-dive & role transition

Escalated from `check_dataguard_lag.sh/.ps1` findings: `apply_lag_high`,
`transport_lag_high`, `mrp_not_running`, `dataguard_dest_errors`. Diagnosis is read-only
(safe to run); **role transitions (switchover/failover) are T3 and require an approval token**.

### Pre-flight checklist (do ALL before any transition)
- [ ] Change ticket / approval token in hand (`--token <TICKET>`).
- [ ] Confirmed which host is PRIMARY and which is STANDBY (`SELECT database_role FROM v$database;`).
- [ ] Recent backup verified and reachable; you know your restore point.
- [ ] Application/connection drain plan agreed; downstream owners notified.
- [ ] DG broker status known (`dgmgrl> show configuration`) OR you are using manual SQL DG.
- [ ] You have a back-out plan (switch back / re-enable apply).
- [ ] Verified no flashback/space pressure that would block the operation.

### Step 1 — Read-only diagnosis (run on the STANDBY first)
```sql
-- lag truth and apply process health
SELECT name, value, time_computed FROM v$dataguard_stats
 WHERE name IN ('transport lag','apply lag','apply finish time');
SELECT process, status, thread#, sequence#, block# FROM v$managed_standby
 WHERE process IN ('MRP0','RFS','LNS','ARCH') ORDER BY process, thread#;
-- received vs applied gap
SELECT thread#, MAX(sequence#) received,
       MAX(CASE WHEN applied='YES' THEN sequence# END) applied
  FROM v$archived_log
 WHERE resetlogs_change# = (SELECT resetlogs_change# FROM v$database)
 GROUP BY thread# ORDER BY thread#;
-- recent DG errors (19c + 23ai)
SELECT message, timestamp FROM v$dataguard_status
 WHERE severity IN ('Error','Fatal') ORDER BY timestamp DESC FETCH FIRST 30 ROWS ONLY;
```
On the PRIMARY:
```sql
SELECT dest_id, status, error, db_unique_name FROM v$archive_dest_status
 WHERE target='STANDBY' AND status<>'INACTIVE';
SELECT severity, message FROM v$dataguard_status
 WHERE severity IN ('Error','Fatal') ORDER BY timestamp DESC FETCH FIRST 30 ROWS ONLY;
```

### Step 2 — Restart managed recovery if MRP0 is not running (STANDBY)
This re-enables apply; it is reversible (you can stop apply again). Still T3-gated because it
changes recovery state. Requires SYSDBA, supplied interactively by the operator.
```sql
-- stop, then restart real-time apply (DG broker OFF case)
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE
  USING CURRENT LOGFILE DISCONNECT FROM SESSION;
```
DG broker ON case:
```
dgmgrl> connect /
dgmgrl> show configuration;
dgmgrl> edit database '<standby_unique_name>' set state='APPLY-ON';
dgmgrl> show database '<standby_unique_name>';
```

### Step 3 — Resolve a transport gap (PRIMARY) before considering transition
```sql
-- re-validate dest, then re-enable if deferred
SELECT dest_id, status, error FROM v$archive_dest_status WHERE target='STANDBY';
ALTER SYSTEM SET log_archive_dest_state_2 = ENABLE;
-- force a log switch to push current redo
ALTER SYSTEM ARCHIVE LOG CURRENT;
```
If gap persists, copy/register missing archives on the standby:
```sql
ALTER DATABASE REGISTER LOGFILE '<path-to-archived-log>';
```

### Step 4 — Switchover (planned, zero data loss) — REQUIRES APPROVAL TOKEN
Prefer the broker. Run from a node that can reach both.
```
dgmgrl> connect /        -- or connect sys@<conn>  (interactive, wallet-backed)
dgmgrl> show configuration verbose;        -- must show SUCCESS, no warnings
dgmgrl> validate database '<target_standby>';   -- "Ready for Switchover: Yes"
dgmgrl> switchover to '<target_standby>';
```
Manual SQL fallback (broker OFF), 19c + 23ai:
```sql
-- on current PRIMARY:
SELECT switchover_status FROM v$database;   -- expect TO STANDBY or SESSIONS ACTIVE
ALTER DATABASE SWITCHOVER TO '<standby_unique_name>' VERIFY;   -- 19c+ verify form
-- if VERIFY clean:
ALTER DATABASE SWITCHOVER TO '<standby_unique_name>';
```

### Step 5 — Failover (UNPLANNED, possible data loss) — REQUIRES APPROVAL TOKEN
Only when the primary is lost and cannot be recovered in time. Confirm primary is truly down.
```
dgmgrl> connect /
dgmgrl> failover to '<target_standby>';
dgmgrl> show configuration;
```
After a failover the OLD primary MUST be reinstated or recreated before it can rejoin:
```
dgmgrl> reinstate database '<old_primary>';
```

### Verification (after Step 2/3/4/5)
```sql
SELECT database_role, open_mode, switchover_status, protection_mode FROM v$database;
SELECT name, value FROM v$dataguard_stats WHERE name IN ('apply lag','transport lag');
SELECT process, status FROM v$managed_standby WHERE process='MRP0';   -- on new standby
```
Broker: `dgmgrl> show configuration;` must report `SUCCESS`.

### Back-out / rollback
- Apply restart (Step 2): re-cancel apply — `ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;`
- Switchover (Step 4): switch back the other direction once lag is clear (repeat Step 4 with roles reversed).
- Failover (Step 5): the only "back-out" is reinstating the old primary (above) or rebuilding it
  from a backup/duplicate; there is no instant undo. This is why failover needs the strongest gate.

---

## <a id="fra-full"></a>fra-full — FRA / recovery area full remediation

Escalated from `check_fra_usage.*` critical findings (FRA near 100%; risk of
`ORA-19809`/`ORA-19804` halting archiving and hanging the database).

### Pre-flight checklist
- [ ] Approval token in hand. [ ] Confirmed which files occupy the FRA
  (`SELECT * FROM v$flash_recovery_area_usage;`). [ ] A valid, current backup exists if
  you intend to delete archivelogs/backups. [ ] Standby (if any) has ALREADY APPLIED the
  archivelogs you plan to delete (`applied='YES'`) — deleting unapplied redo breaks DG.

### Diagnosis (read-only)
```sql
SELECT * FROM v$recovery_file_dest;                 -- size, used, reclaimable
SELECT file_type, percent_space_used, percent_space_reclaimable, number_of_files
  FROM v$flash_recovery_area_usage ORDER BY percent_space_used DESC;
SELECT name, space_limit/1024/1024/1024 gb_limit, space_used/1024/1024/1024 gb_used
  FROM v$recovery_file_dest;
```

### Options (least to most destructive — all T3-gated)
1. **Grow the FRA (reversible, preferred):**
   ```sql
   ALTER SYSTEM SET db_recovery_file_dest_size = <new_size>G SCOPE=BOTH;
   ```
2. **Back up archivelogs to tape/secondary and let RMAN reclaim:**
   ```
   RMAN> BACKUP ARCHIVELOG ALL NOT BACKED UP;
   RMAN> DELETE NOPROMPT ARCHIVELOG ALL BACKED UP 1 TIMES TO DEVICE TYPE SBT
         COMPLETED BEFORE 'SYSDATE-1';
   ```
3. **Delete obsolete/expired backups within retention (DESTRUCTIVE):**
   ```
   RMAN> CROSSCHECK ARCHIVELOG ALL; CROSSCHECK BACKUP;
   RMAN> DELETE NOPROMPT OBSOLETE;
   RMAN> DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
   ```
   For DG: only delete archivelogs already applied on ALL standbys —
   `RMAN> CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY;` first.

### Verification
```sql
SELECT percent_space_used FROM v$flash_recovery_area_usage;
SELECT space_used/space_limit*100 pct FROM v$recovery_file_dest;
```
Confirm archiving resumed: `ARCHIVE LOG LIST;` / `SELECT * FROM v$archive_dest_status WHERE status='ERROR';` returns none.

### Back-out / rollback
- FRA grow is reversible (`ALTER SYSTEM SET db_recovery_file_dest_size` back down once safe).
- Deletions are NOT reversible — this is why a verified backup and applied-on-standby
  confirmation are mandatory pre-flight items.

---

## <a id="listener-restart"></a>listener-restart — listener down / not serving remediation

Escalated from `check_listener.*` finding `listener_down` or no `READY` service handlers.

### Pre-flight checklist
- [ ] Approval token in hand. [ ] Confirmed the listener is actually down (not just a
  transient `tnsping` blip): `lsnrctl status [<listener_name>]`. [ ] You know the GI/RAC
  vs single-instance topology (RAC listeners are clusterware resources — manage via srvctl,
  NOT lsnrctl). [ ] Maintenance window / connection impact understood (restart drops no
  established sessions but briefly refuses NEW connections).

### Diagnosis (read-only)
```bash
lsnrctl status                 # READY services? handler count? errors?
lsnrctl services
tnsping <service_or_alias>
# RAC:
srvctl status listener
srvctl status scan_listener
```

### Action — single instance (T3-gated; reversible)
```bash
lsnrctl stop  <listener_name>
lsnrctl start <listener_name>
# if services not registered, re-register from the instance:
#   SQL> ALTER SYSTEM REGISTER;
```

### Action — RAC / GI (use srvctl, NEVER lsnrctl directly)
```bash
srvctl stop  listener -listener <name>
srvctl start listener -listener <name>
srvctl stop  scan_listener && srvctl start scan_listener
```

### Verification
```bash
lsnrctl status                 # expect "READY" handlers for each service
tnsping <service_or_alias>     # expect OK with low ms
```
```sql
SQL> ALTER SYSTEM REGISTER;     -- force PMON re-registration if a service is missing
```

### Back-out / rollback
- A restart is self-contained; if the listener fails to come back, revert any
  `listener.ora`/`sqlnet.ora` change you made and restart again, or fail connections over
  to a surviving node/SCAN listener (RAC) while you investigate.

---

## <a id="rac-node-recovery"></a>rac-node-recovery — RAC node / instance down remediation

Escalated from `rac_monitor.*` (resource OFFLINE / node down) or `rac_instance_status.sql`
(`instances_not_open > 0`, `gc_blocks_lost` rising). Node eviction / clusterware restart is
**T3 structural** and requires an approval token.

### Pre-flight checklist
- [ ] Approval token in hand. [ ] Confirmed which node/instance is down and WHY
  (alert log, `ocssd.log`, `crsd.log`, `$ORACLE_BASE/diag/...`). [ ] Surviving node(s)
  healthy and carrying the load. [ ] No split-brain in progress. [ ] You understand that
  `crsctl stop crs -f` evicts the node — coordinate, never do two nodes at once.

### Diagnosis (read-only)
```bash
crsctl status resource -t            # full resource tree: db, instances, listeners, asm, vip, scan
crsctl check cluster -all
srvctl status database -d <db_unique_name>
srvctl status asm
olsnodes -n -s -t
```
```sql
SELECT inst_id, instance_name, status, database_status FROM gv$instance ORDER BY inst_id;
SELECT inst_id, SUM(total_waits) lost FROM gv$system_event
 WHERE event IN ('gc cr block lost','gc current block lost') GROUP BY inst_id;
```

### Action — restart a single instance (T3-gated; reversible)
```bash
srvctl stop  instance -d <db_unique_name> -i <instance_name>
srvctl start instance -d <db_unique_name> -i <instance_name>
srvctl status database -d <db_unique_name>
```

### Action — restart clusterware on ONE node (more invasive)
```bash
# as root on the affected node only:
crsctl stop crs            # graceful; add -f only if it will not stop
crsctl start crs
crsctl check cluster -all
```

### Verification
```bash
crsctl status resource -t            # all expected resources ONLINE on the recovered node
srvctl status database -d <db_unique_name>   # all instances "is running"
```
```sql
SELECT inst_id, status FROM gv$instance ORDER BY inst_id;   -- all OPEN
```

### Back-out / rollback
- Instance restart is reversible (stop again). Clusterware restart: if the node will not
  rejoin, keep it stopped (let the surviving node(s) serve) and escalate to clusterware
  recovery / Oracle Support; do NOT loop `crsctl stop -f` which can corrupt the OCR/voting state.
