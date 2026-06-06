# Oracle DBA - Incident & Problem Management: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / OUTAGE / DEEP-RCA / HA).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs the destructive actions below (kill
>   session, instance/clusterware restart, oradebug dumps, applying a one-off patch).
>   By design. The T1/T2 scripts in `scripts/` deliberately **refuse** these and print
>   the relevant section here instead.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands by
>   hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not kill, do not restart, do not dump, do not patch.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Read-only diagnosis (the `scripts/`
  and `sql/` in this skill) uses it freely. Never SYS/SYSTEM **unless a step below
  explicitly says `AS SYSDBA`** — a few actions (instance restart, `ALTER SYSTEM KILL
  SESSION` in some configs, oradebug) genuinely need SYSDBA. When SYSDBA is required
  the operator supplies that privileged connection **interactively**; it is never the
  default and never auto-executed.
- **Host operations** (instance/listener/clusterware restart via `srvctl`/`sqlplus`,
  `adrci`, `tfactl`/`ahf`, `opatch`) connect with **OS / wallet authentication only**.
  **NEVER** put `user/password@db` on any command line.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<SID>`, `<PDB_NAME>`, `<CHG...>`
  are values you substitute, not secrets. My-Oracle-Support CSI/SSO credentials live in
  a site SR hook or are entered interactively by the human — never in a file here.
- **Logging**: when an operator drives a procedure from a wrapper, log each
  significant event with `log_event incident <task> T3 false <outcome> ...`. Canonical
  log paths:
  - Linux:   `/var/log/oracle-dba/incident/incident.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/incident/incident.log`
- **Approval gate (every section).** Before any destructive step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token incident <task-id> \
    ".claude/skills/oracle-dba/incident-problem-management/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 / INC0012345 supplied via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill incident -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/incident-problem-management/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       For a SEV1 production-down event the bridge/war-room is open (see `#war-room`).
2. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB` / PDB
       name / host. Acting on the wrong instance turns one incident into two.
3. [ ] **Symptom captured, not guessed**: you have the actual error/trace/blocking tree
       in front of you (run the read-only `scripts/*` first). Do not act on a hunch.
4. [ ] **Blast radius understood**: who/what is affected by the action (a kill aborts one
       session's transaction; an instance restart is a full outage; a clusterware bounce
       can evict a node). Stakeholders informed for anything outage-causing.
5. [ ] **Rollback / abort plan open** in front of you (the section's last subsection).
6. [ ] **Data Guard / RAC awareness**: on a DG primary, an instance restart fails over
       services or pauses transport; on RAC a node action can trigger reconfiguration.
       Coordinate with the HA / Data Guard skill before role-affecting actions.
7. [ ] **Diagnostics preserved first**: for any internal error / hang, COLLECT before you
       CLEAR (`scripts/collect_diagnostics.sh`, or the `adrci`/oradebug steps below).
       Restarting to "make it go away" destroys the evidence Oracle Support needs.
8. [ ] **Communication**: declare start of the action on the incident bridge; have the
       KEDB (`references/kedb.md`) and `references/version-notes.md` to hand.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Service / component restart (instance, clusterware, DB service) | [`#service-restart`](#service-restart) | `srvctl`/`sqlplus`/`crsctl` restart of outage-causing components |
| 2 | Hang / deadlock resolution (kill, hanganalyze, systemstate) | [`#hang-deadlock`](#hang-deadlock) | `ALTER SYSTEM KILL SESSION`, `oradebug hanganalyze`/`systemstate` |
| 3 | Root cause analysis (RCA) | [`#rca`](#rca) | structured RCA method, evidence, timeline, writeup |
| 4 | ORA-00600 / ORA-07445 internal-error analysis | [`#ora-600-7445`](#ora-600-7445) | ADR incident package, MOS lookup, patch decision |
| 5 | Working an Oracle SR to resolution | [`#working-sr`](#working-sr) | SR lifecycle, one-off patch / workaround application |
| 6 | Performance-incident war-room | [`#war-room`](#war-room) | SEV1 live triage, roles, decision branches |

---

<a id="service-restart"></a>
## 1. Service / component restart (instance, clusterware, DB service) — TIER 3

**Anchor:** `#service-restart` · **task-id:** `service-restart` (T3 escalation of the L1 task)

### When it applies
`scripts/service_restart.{sh,ps1}` restarts a **listener** safely at T2 (reversible,
low blast radius). It **REFUSES** `--target instance|database|clusterware|crs|asm` and
prints this section, because restarting those is an **outage-causing, not-trivially-
reversible** action. Use this runbook when, after read-only triage, a restart of the
**database instance**, a **clusterware stack**, or a **CRS-managed service** is the
chosen remediation (e.g. instance wedged after a resolved root cause, a service must be
relocated).

> Restarting is almost never the *fix* — it is a last resort that **destroys
> diagnostic state**. Collect diagnostics first (`scripts/collect_diagnostics.sh`,
> `#ora-600-7445`) and confirm the underlying cause, or you will simply re-incident.

### Pre-flight checklist (in addition to the universal list)
- [ ] Read-only triage done (`scripts/incident_triage.sh`); you know *why* a restart is
      needed and that nothing less invasive (kill one session, clear one resource) works.
- [ ] **Diagnostics already collected** (the restart will wipe in-memory state).
- [ ] Outage window / approval for the affected service confirmed with stakeholders.
- [ ] On **Data Guard**: decide restart-primary vs switchover. A primary instance bounce
      pauses redo transport; if HA is the goal prefer a controlled switchover (HA skill).
- [ ] On **RAC**: confirm whether one instance restart suffices (others stay up — rolling)
      or the whole DB; a `crsctl stop crs` is a **node-level** outage and may trigger
      reconfiguration on surviving nodes.
- [ ] Approval token. Gate with `require_approval_token incident service-restart ...#service-restart`.

### Diagnose first (read-only, safe — via dba_ai_conn / OS)
```sql
-- dba_ai_conn read-only: is the instance actually wedged, or just one session?
SELECT status, database_status, logins, active_state FROM v$instance;
SELECT COUNT(*) blocked FROM v$session WHERE blocking_session IS NOT NULL;
```
```text
# Host (OS/wallet auth):
srvctl status database -d <db_unique_name>          # RAC / Grid Infra managed
srvctl status listener
crsctl status resource -t                           # clusterware resource state (Grid)
adrci> show alert -tail 50                           # last alert-log lines
```

### Execution paths (OUTAGE — only after token accepted)

**A) Single-instance database restart (Grid-managed — preferred, uses OCR config):**
```text
# OS/wallet auth. Clean stop then start; 19c and 23ai identical.
srvctl stop  database -d <db_unique_name> -o immediate    # graceful; -o abort only if hung
srvctl start database -d <db_unique_name>
srvctl status database -d <db_unique_name>
```

**B) Single-instance database restart (no Grid — sqlplus AS SYSDBA, interactive):**
```sql
-- AS SYSDBA (operator-supplied, interactive). Prefer IMMEDIATE; ABORT only if IMMEDIATE hangs.
SHUTDOWN IMMEDIATE;
STARTUP;
-- If you must SHUTDOWN ABORT, the next STARTUP performs crash recovery — expect it.
SELECT open_mode FROM v$database;            -- expect READ WRITE
```

**C) One RAC instance (rolling — other instances stay up):**
```text
srvctl stop  instance -d <db_unique_name> -i <instN> -o immediate
srvctl start instance -d <db_unique_name> -i <instN>
```

**D) Relocate / restart a CRS-managed DB service (no full outage):**
```text
srvctl status service -d <db_unique_name> -s <service_name>
srvctl stop    service -d <db_unique_name> -s <service_name>
srvctl start   service -d <db_unique_name> -s <service_name>
# or relocate to another instance:
srvctl relocate service -d <db_unique_name> -s <service_name> -oldinst <i1> -newinst <i2>
```

**E) Clusterware stack (node-level — highest blast radius; coordinate first):**
```text
# As root (interactive). Stopping CRS on a node is a NODE OUTAGE.
crsctl stop  crs                 # this node only; surviving nodes reconfigure
crsctl start crs
crsctl check crs
```
> **23ai delta:** `srvctl`/`crsctl` syntax is unchanged from 19c. 23ai single-instance
> may run without Grid Infra (use path B). Confirm management model before choosing A vs B.

### Verification
```sql
SELECT status, database_status FROM v$instance;          -- OPEN / ACTIVE
SELECT open_mode, database_role FROM v$database;          -- READ WRITE (+ correct role)
SELECT name, open_mode FROM v$pdbs;                        -- PDBs OPEN as expected (save-state honoured)
```
```text
srvctl status database -d <db_unique_name>
lsnrctl status                                            # service registered
```
- [ ] Application connectivity restored; the original symptom is gone (not just hidden).
- [ ] `log_event incident service-restart T3 false ok target=<...> ...` recorded.

### Rollback / abort guidance
- A graceful `stop ... -o immediate` is the safe path; if it hangs, escalate to `-o abort`
  / `SHUTDOWN ABORT` knowingly (crash recovery follows). There is no "undo" of a restart —
  the only forward path on a failed start is to diagnose the start failure (alert log /
  `STARTUP MOUNT` + `ALTER DATABASE OPEN` step-through), not to keep retrying blindly.
- On RAC, if a node fails to rejoin after `crsctl start crs`, do **not** force-evict other
  nodes; engage the HA skill / Oracle Support (clusterware troubleshooting is its own T3).
- If PDBs do not auto-open after a CDB restart, confirm saved state:
  `ALTER PLUGGABLE DATABASE <PDB> SAVE STATE;` (multitenant skill).

---

<a id="hang-deadlock"></a>
## 2. Hang / deadlock resolution (kill, hanganalyze, systemstate) — TIER 3

**Anchor:** `#hang-deadlock` · **task-id:** `hang-deadlock`

### When it applies
`scripts/hang_deadlock_analyze.{sh,ps1}` (T1) describes the blocking tree, lock waits and
recent ORA-00060s read-only and flags a suspected hang — it **never** kills a session or
takes a dump. Use this runbook when the analysis shows a **blocker that must be killed**,
or a **true instance hang** that needs an `oradebug hanganalyze` / `systemstate` dump for
RCA. Killing a session aborts (rolls back) its in-flight transaction → destructive.

> Deadlocks (ORA-00060) are auto-resolved by Oracle (it kills one statement) — they are an
> **application design** fix (consistent locking order + FK indexes), not a DBA kill. Only
> intervene for a *blocking hang* where a session is stuck and others pile up behind it.

### Pre-flight checklist (plus universal list)
- [ ] Read-only analysis done; you have the **root blocker** SID/SERIAL#, the SQL it ran,
      and evidence it is genuinely stuck (long `last_call_et`, INACTIVE while others wait).
- [ ] Confirm the blocker is **not** a critical background/Data Guard/recovery process.
- [ ] For a suspected **instance hang**: a second DBA session can still connect
      (`sqlplus -prelim` if normal connect hangs) to take the dump.
- [ ] **Capture the dump BEFORE the kill/restart** if RCA is needed (evidence first).
- [ ] Approval token. Gate: `require_approval_token incident hang-deadlock ...#hang-deadlock`.

### Identify the blocker (read-only, safe — dba_ai_conn)
```sql
-- Root blockers and the chain (same data scripts/hang_deadlock_analyze.sql shows):
SELECT s.sid, s.serial#, s.username, s.status, s.last_call_et, s.sql_id,
       s.blocking_session, s.event, s.seconds_in_wait
FROM   v$session s
WHERE  s.sid IN (SELECT blocking_session FROM v$session WHERE blocking_session IS NOT NULL)
   OR  s.blocking_session IS NOT NULL
ORDER  BY s.blocking_session NULLS FIRST, s.seconds_in_wait DESC;
-- What is the blocker actually running / holding?
SELECT sql_text FROM v$sql WHERE sql_id = '<blocker_sql_id>';
```

### Capture a hang dump for RCA (read-only on data; writes a trace — token required)
> Needs **SYSDBA**, supplied interactively. Identical on 19c and 23ai.
```sql
-- Preferred modern path: V$WAIT_CHAINS already shows the chain; for a full dump:
-- (use a -prelim connect if a normal connect also hangs)
--   sqlplus -prelim / as sysdba
SQL> ORADEBUG SETMYPID
SQL> ORADEBUG UNLIMIT
SQL> ORADEBUG HANGANALYZE 3
SQL> -- wait ~60s, repeat HANGANALYZE 3 to show progress/deltas
SQL> ORADEBUG HANGANALYZE 3
SQL> ORADEBUG DUMP SYSTEMSTATE 266       -- level 266 = systemstate with short stacks
SQL> ORADEBUG TRACEFILE_NAME             -- note the trace path for the SR
```
> Prefer `scripts/collect_diagnostics.sh --incident <ID>` (AHF/TFA) to package the traces
> with the alert log automatically. `V$WAIT_CHAINS` (Hang Manager source) is the
> least-invasive first look on both releases; in RAC, Hang Manager may already have acted.

### Kill the blocker (DESTRUCTIVE — aborts its transaction — token required)
```sql
-- AS SYSDBA or a user with ALTER SYSTEM. Mark + immediate so PMON cleans up:
ALTER SYSTEM KILL SESSION '<sid>,<serial#>' IMMEDIATE;
-- If the session is in a non-interruptible call, mark it for kill and let it clear:
-- ALTER SYSTEM KILL SESSION '<sid>,<serial#>';
-- RAC (session on another instance): include the instance id (12c+ / 19c / 23ai):
-- ALTER SYSTEM KILL SESSION '<sid>,<serial#>,@<inst_id>' IMMEDIATE;
-- Last resort if KILL will not clear and the process must go (OS-level):
--   Linux:   kill -9 <spid>     (find spid: SELECT spid FROM v$process p JOIN v$session s ON s.paddr=p.addr WHERE s.sid=<sid>;)
--   Windows: orakill <SID> <thread>   (legacy) — prefer ALTER SYSTEM KILL first
```
> `IMMEDIATE` rolls back the killed transaction and frees locks at once. A bare KILL marks
> the session "killed" and waits for it to reach a safe point. 19c and 23ai identical.

### Verification
```sql
SELECT sid, serial#, status FROM v$session WHERE sid = <sid>;   -- gone or 'KILLED'
SELECT COUNT(*) still_blocked FROM v$session WHERE blocking_session IS NOT NULL;  -- should drop
```
- [ ] Waiters released; application throughput recovers.
- [ ] If a dump was taken: trace path recorded and attached to the SR (`#working-sr`).
- [ ] `log_event incident hang-deadlock T3 false ok killed_sid=<sid> ...`.

### Rollback / abort guidance
- A killed transaction is **rolled back** — there is no "un-kill". Confirm with the app
  owner that aborting that unit of work is acceptable **before** the kill (the change
  ticket should say so). If you killed the wrong session, the app simply re-runs its work.
- If the kill does **not** clear (session stuck in a kernel call), do not spam KILL; take a
  systemstate dump and escalate to `#ora-600-7445` / Oracle Support — a stuck-unkillable
  session is often a bug or an OS/IO stall, and an instance restart (`#service-restart`)
  may be the only path (collect diagnostics first).
- For a whole-instance hang where even `-prelim` cannot help: that is a `#service-restart`
  decision — but **capture the systemstate first** or RCA is impossible.

---

<a id="rca"></a>
## 3. Root cause analysis (RCA) — TIER 3

**Anchor:** `#rca` · **task-id:** `rca`

### When it applies
After an incident is **mitigated** (service restored), produce a defensible root-cause
analysis: what happened, why, and what prevents recurrence. This is an L3 **judgement +
writeup** task — there is no automation that "finds the root cause"; the `scripts/`/`sql/`
in this skill gather the *evidence*, and this runbook is the *method*. Classified T3
because RCA conclusions drive change (patches, config, design) and must not be machine-
asserted.

### Pre-flight checklist (plus universal list)
- [ ] Incident is mitigated; you are not still firefighting (if you are, go to `#war-room`).
- [ ] Evidence preserved: `scripts/collect_diagnostics.sh --incident <ID>` zip, alert log,
      AWR/ASH for the window, the incident ledger entries, app/monitoring timelines.
- [ ] Time window precisely bounded (start of impact → recovery) for `scripts/incident_investigation.sh --window-hours N`.

### Method (read-only, evidence-driven — safe)
1. **Build the timeline.** `scripts/incident_investigation.sh --incident <ID> --window-hours <N>`
   correlates alert-log events, ADR incidents, ASH top waits/SQL, and recently changed
   parameters. Add app/monitoring/deploy events to get a single ordered timeline.
2. **Pull the performance picture** (Diagnostics Pack):
   ```sql
   -- dba_ai_conn read-only. AWR around the window (find snap ids first):
   SELECT snap_id, begin_interval_time FROM dba_hist_snapshot
    WHERE begin_interval_time BETWEEN TIMESTAMP '<start>' AND TIMESTAMP '<end>' ORDER BY snap_id;
   -- Then generate AWR/ASH (or use the performance-tuning skill):
   --   @?/rdbms/admin/awrrpt.sql           (AWR between two snaps)
   --   @?/rdbms/admin/ashrpt.sql           (ASH for the exact minutes of impact)
   SELECT * FROM TABLE(DBMS_WORKLOAD_REPOSITORY.AWR_DIFF_REPORT_TEXT(:dbid,1,:s1,:e1,:dbid,1,:s2,:e2));
   ```
3. **Find the dominant constraint**: top wait class in ASH for the impact minutes (CPU,
   I/O, concurrency, commit, network, config). One symptom usually dominates — anchor RCA there.
4. **Apply "5 whys" against the evidence**, not memory. Each "why" must cite a query/log
   line. Distinguish **trigger** (what set it off — a deploy, a data-volume change, a job)
   from **root cause** (the latent weakness — a missing index, undersized undo, a bug).
5. **Classify**: change-induced / capacity / data-driven / bug (internal error → `#ora-600-7445`)
   / human / dependency. Map the ORA code(s) to `references/kedb.md`.

### RCA writeup (the deliverable)
Record under the problem record / KEDB. Minimum structure:
```text
Incident:        <INC...>   Severity: <SEV>   Window: <start>–<end> (UTC)  Duration: <m>
Impact:          <who/what, quantified — sessions, tx/s lost, SLA>
Timeline:        <ordered, timestamped, evidence-cited>
Trigger:         <the proximate event>
Root cause:      <the latent cause, with evidence>
Why-not-caught:  <monitoring/test gap>
Resolution:      <what restored service — link the #hang-deadlock / #service-restart action>
Corrective:      <permanent fix + owner + due date>   (e.g. add FK index; raise UNDO_RETENTION; apply patch)
Preventive:      <detection: new threshold/alert; KEDB entry: scripts/kedb_document.sh --code ...>
```
- [ ] A **KEDB entry** is created/updated for any recurring error (`scripts/kedb_document.sh`).
- [ ] Corrective actions have **owners and dates**; preventive monitoring is filed.
- [ ] `log_event incident rca T3 false ok incident=<ID> root_cause_class=<...>`.

### Rollback / abort guidance
- RCA is analysis — nothing to roll back. The risk is a **wrong conclusion**: if evidence
  is thin, say "probable cause" and keep the problem record open rather than asserting a
  root cause you cannot defend. Never let an automated agent declare root cause; it drafts,
  a human signs off.

---

<a id="ora-600-7445"></a>
## 4. ORA-00600 / ORA-07445 internal-error analysis — TIER 3

**Anchor:** `#ora-600-7445` · **task-id:** `ora-600-7445`

### When it applies
An **internal error** appeared: `ORA-00600 [internal check]` (kernel consistency check) or
`ORA-07445 [function/signal]` (server-process OS exception / core dump). `scripts/ora_error_diagnose.sh
--code 00600|07445` flags these and routes here. These are **bug-class** events: do NOT
attempt a code-level fix and do NOT restart to "clear" them before collecting evidence.

### Pre-flight checklist (plus universal list)
- [ ] The **first-occurrence** trace identified (earliest in the alert log — later
      occurrences may be cascades). The bracket arguments / failing function noted.
- [ ] **No restart yet** — the ADR incident + traces must be captured first.
- [ ] CSI / MOS access available (via the SR hook or a human) for the lookup + SR.
- [ ] Approval token (these often precede a one-off patch — see `#working-sr`).

### Collect the incident package (read-only on data; writes a package — safe to run)
```text
# Preferred: AHF/TFA packages the alert log + traces + incident automatically.
scripts/collect_diagnostics.sh --incident <ID> --since 4h --execute       # T2

# Manual ADR path (adrci; OS auth) — list and pack the incident:
adrci> show problem                                   # problem_key groups the incidents
adrci> show incident -mode detail -p "problem_key='ORA 600 [<arg1>]'"
adrci> ips create package problem <problem_id>        # build a ZIP for the SR
adrci> ips generate package <pkg_id> in "/tmp"
adrci> show alert -p "message_text like '%ORA-00600%'"
```
```sql
-- dba_ai_conn read-only: confirm what the diagnose script found.
SELECT incident_id, problem_key, create_time, status FROM v$diag_incident ORDER BY create_time DESC FETCH FIRST 20 ROWS ONLY;
SELECT name, value FROM v$diag_info WHERE name IN ('ADR Home','Diag Trace','Diag Incident');
```

### Analyse + decide (judgement — token required before any patch/workaround)
1. **Read the bracket argument(s) / failing function** — for ORA-00600 the **first**
   argument is the internal check id; for ORA-07445 the function name + signal. These are
   the MOS search keys.
2. **Search My Oracle Support** for `ORA-600 [<first-arg>]` / `ORA-7445 [<function>]` at your
   **exact RU/patch level and platform**. Most internal errors are known bugs with a fix
   in a later RU, a one-off patch, or a documented workaround.
3. **Triage severity**: is it isolated/transient (log + monitor) or recurring/spreading
   (block corruption? dictionary? → may need media/block recovery via the backup-and-recovery
   skill `#block-recover`)? Internal errors that touch SYSTEM/UNDO or report ORA-01578 are
   escalated immediately.
4. **Decision branch:**
   - *Known bug, fix in a future RU* → schedule the RU (patching skill); apply the interim
     **one-off patch** only under change control (`#working-sr`).
   - *Documented workaround* (event/parameter) → apply under change control; record in KEDB.
   - *Unknown / no match* → open/raise an SR with the package (`#working-sr`), severity per
     impact; do not guess a fix.
> 19c vs 23ai: ADR / `adrci` / `V$DIAG_*` / IPS packaging are identical. The *set* of known
> internal-error bugs differs by release — always search MOS for **your** version.

### Verification
- [ ] Incident package generated and attached to the SR.
- [ ] First-occurrence root identified (bug id / function), KEDB updated
      (`scripts/kedb_document.sh --code 600 ...`).
- [ ] If a patch/workaround applied: error no longer reproduces; `log_event incident
      ora-600-7445 T3 false ok arg=<...> bug=<...>`.

### Rollback / abort guidance
- Analysis/packaging changes nothing — safe to abort. The risk is a **premature
  remediation**: never apply a one-off patch or set an undocumented event/underscore
  parameter except as explicitly directed by Oracle Support under the change ticket
  (`#working-sr` covers patch apply + rollback). Restarting to clear an internal error
  **before** packaging the incident is the classic mistake — it discards the only evidence.

---

<a id="working-sr"></a>
## 5. Working an Oracle SR to resolution — TIER 3

**Anchor:** `#working-sr` · **task-id:** `working-sr`

### When it applies
An Oracle Service Request is open and must be **driven to resolution** — providing
diagnostics, applying Support-recommended one-off patches / workarounds, and verifying.
`scripts/sr_log.sh` prepares + registers the SR package locally; this runbook is the
human lifecycle. Classified T3 because the actions Support asks for (apply a one-off
patch, set an event, run a diagnostic script as SYSDBA) are change-controlled and can be
destructive.

### Pre-flight checklist (plus universal list)
- [ ] SR package prepared (`scripts/sr_log.sh --incident <ID> --severity <1-4> --summary "..." --diag <zip>`).
- [ ] Diagnostics attached (`scripts/collect_diagnostics.sh` zip; for internal errors the
      IPS package from `#ora-600-7445`).
- [ ] MOS access (SR hook or human). **Never** put CSI/SSO creds in a file or argv.
- [ ] For any patch/workaround step: separate **non-prod test** available; backup/restore
      point taken (backup-and-recovery skill `restore_point.sh create`); rollback plan ready.
- [ ] Approval token per change.

### Lifecycle (each Support-directed change is its own gated action)
1. **Open / update** the SR with the package and a precise problem statement + config
   facts (`sql/sr_config_facts.sql` seeded the draft). Set the correct **MOS severity**
   (1 = production down → request a duty manager / 24x7).
2. **Respond fast to Support's diagnostic requests.** Run only what you understand; run
   read-only scripts via `dba_ai_conn`, host scripts as the owner. Re-collect with AHF/TFA
   if asked. Keep the SR updated so it does not stall.
3. **Apply a one-off / interim patch (OPatch — under change control):**
   ```text
   # Test in non-prod FIRST. OS/wallet auth; 19c and 23ai use OPatch.
   opatch lsinventory                         # record current inventory (rollback baseline)
   opatch prereq CheckConflictAgainstOHWithDetail -ph <patch_dir>
   # stop the instance/services per #service-restart, then:
   opatch apply <patch_dir>
   # datapatch for any SQL changes (run once DB is open):
   $ORACLE_HOME/OPatch/datapatch -verbose
   ```
   Detailed patch mechanics + rollback are owned by the **patching-and-upgrades** skill —
   cross-reference it; this runbook only sequences the SR-driven decision.
4. **Apply a workaround** (event / parameter Support specifies) — under change control,
   recorded verbatim in the SR and the KEDB; revert when the permanent fix lands.
5. **Verify + close.** Reproduce the original test; confirm the error is gone. Update the
   KEDB (`scripts/kedb_document.sh --code <c> --sr <sr-id> ...`) and the problem record.

### Verification
- [ ] The original symptom no longer reproduces in the affected environment.
- [ ] SR updated with the verification evidence; closed with Support's agreement.
- [ ] KEDB entry carries the SR / MOS note id for next time.
- [ ] `log_event incident working-sr T3 false ok sr=<id> outcome=resolved`.

### Rollback / abort guidance
- **One-off patch**: roll back with `opatch rollback -id <patch_id>` + `datapatch -verbose`,
  then restart per `#service-restart`; restore from the pre-patch restore point if needed
  (backup-and-recovery skill). Never apply an untested patch directly to production.
- **Workaround event/parameter**: revert the exact `ALTER SYSTEM ... SCOPE=...` you set
  (note prior value before changing); confirm via `V$PARAMETER`.
- If a Support action makes things worse, stop, restore the restore point, and update the
  SR — do not keep layering changes.

---

<a id="war-room"></a>
## 6. Performance-incident war-room (SEV1 live triage) — TIER 3

**Anchor:** `#war-room` · **task-id:** `war-room`

### When it applies
A **SEV1 performance/availability incident is live** (production down or severely
degraded) and a coordinated war-room/bridge is running. This is the high-pressure,
judgement-heavy L3 task: rapid, *reversible-first* triage with explicit decision branches,
keeping evidence while restoring service. Classified T3 because the candidate actions
(kill, restart, failover, patch) are destructive/outage-causing and must be gated.

### Roles (assign at bridge open)
- **Incident Commander** — owns decisions + the change ticket; the only one who authorises
  a T3 action (supplies the approval token). Keeps the timeline.
- **DBA (hands-on)** — runs the read-only scripts, proposes options with blast radius.
- **App / infra leads** — recent changes, dependency status, business impact.
- **Scribe** — timestamps every observation and action (feeds `#rca`).

### Live triage loop (read-only first — every cycle)
```bash
# 1) One-shot situational snapshot (read-only): role/status, internal errors, blocking, longest wait.
scripts/incident_triage.sh --incident <INC...>
# 2) If blocking is implicated:
scripts/hang_deadlock_analyze.sh
# 3) Correlate the live window:
scripts/incident_investigation.sh --incident <INC...> --window-hours 1
```
```sql
-- dba_ai_conn read-only: what is consuming the DB right now? (live ASH)
SELECT NVL(event,'ON CPU') event, COUNT(*) active
FROM   v$active_session_history
WHERE  sample_time > SYSTIMESTAMP - INTERVAL '5' MINUTE
GROUP  BY NVL(event,'ON CPU') ORDER BY active DESC FETCH FIRST 10 ROWS ONLY;
SELECT sql_id, COUNT(*) active FROM v$active_session_history
WHERE  sample_time > SYSTIMESTAMP - INTERVAL '5' MINUTE AND sql_id IS NOT NULL
GROUP  BY sql_id ORDER BY active DESC FETCH FIRST 10 ROWS ONLY;
SELECT COUNT(*) sessions, status FROM v$session GROUP BY status;
```

### Decision branches (least-invasive first; each T3 step is token-gated)
- **One rogue SQL / session dominates** → least-invasive: cancel just that call (`ALTER
  SYSTEM CANCEL SQL '<sid>,<serial#>'` on 19c+/23ai) or kill the session (`#hang-deadlock`)
  rather than touching the instance. Capture the SQL + plan first.
- **Blocking-lock pile-up / hang** → `#hang-deadlock` (capture chain → kill root blocker;
  systemstate if a true hang).
- **Internal error / corruption (ORA-00600/07445/01578)** → `#ora-600-7445`; if datafile/block
  corruption, engage backup-and-recovery `#block-recover` / `#media-recover`.
- **Resource exhaustion** (sessions/processes maxed, FRA full, archiver stuck `LOG_ARCHIVE`)
  → relieve the specific resource (kill idle sessions, clear FRA per backup skill) before
  any restart.
- **Instance wedged, nothing less works** → `#service-restart` (collect diagnostics first).
- **Host/site failure or unrecoverable primary** → Data Guard **switchover/failover** is the
  HA skill's runbook — the IC decides failover; do not improvise role transitions here.

### Communication cadence
- IC posts status every **15 minutes** (SEV1): current symptom, action in flight, ETA.
- **Reversible actions** (cancel SQL, kill one session, relieve a resource) preferred while
  the cause is still uncertain. **Outage/irreversible actions** (instance restart, failover)
  only when the IC has authorised and stakeholders are informed.
- Scribe's timestamped log becomes the `#rca` timeline.

### Verification (incident exit)
- [ ] Service restored to SLA; the dominant wait/symptom from the triage loop is gone.
- [ ] All T3 actions taken were token-gated and logged
      (`log_event incident war-room T3 false ok action=<...>`).
- [ ] Hand off to **problem management**: open the problem record, schedule `#rca`, ensure
      diagnostics were preserved before any clearing restart.

### Rollback / abort guidance
- The war-room discipline *is* the safety: never escalate to a more destructive action
  while a reversible one is still being evaluated; never restart/failover before capturing
  diagnostics; if an action does not help, **revert it** (un-blackout, restart a stopped
  service) before trying the next, so the timeline stays clean for RCA.
- A failover is **not trivially reversible** (old primary needs reinstate/rebuild) — that is
  an explicit IC decision with the HA skill, never a reflex.

---

## Cross-references & escalation

- **Triage / ack / escalate / listener restart / read-only diagnosis** (T1/T2) live in this
  skill's `scripts/` and `sql/` (auto-executable; T2 with `--dry-run` default). They are the
  *inputs* these T3 runbooks build on — run them first, every time.
- **Block/media/PITR recovery** for corruption-class incidents → **backup-and-recovery** skill
  (`references/runbooks.md#block-recover`, `#media-recover`, `#pitr`).
- **Switchover / failover / reinstate** → **HA / Data Guard** skill — never improvise here.
- **One-off / RU patch mechanics + rollback** → **patching-and-upgrades** skill.
- **Deep SQL/plan/wait tuning** beyond the war-room snapshot → **performance-tuning** skill.
- **Version deltas (19c vs 23ai)** noted inline are consolidated in `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**. If
  an agent is asked to "just kill it / just restart it / just fix the ORA-600", the correct
  response is to print the relevant section, log `outcome=blocked code=6`, and wait for a
  human with a token.
