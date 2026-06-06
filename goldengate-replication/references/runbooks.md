# GoldenGate / Replication - Tier-3 runbooks (PRINT-only)

These runbooks are **Tier 3: destructive / structural / recovery**. They are
**printed for a human operator and NEVER self-executed** by any script in this
skill. Each is gated by `require_approval_token` / `Require-ApprovalToken`:

- The operator supplies a real change ticket via `--token <TICKET>` or env
  `ODB_APPROVAL_TOKEN`. Placeholders (empty / `TODO` / `CHANGE_ME` / `none`)
  are rejected (exit `ERR_APPROVAL`=6). The token value is NEVER logged.
- T1/T2 automation does the safe half (observe / prepare / reversible); the
  irreversible half lives here and is operator-driven.
- SYSDBA is a T3 exception: only inside a runbook that explicitly calls for it,
  supplied interactively by the operator - never the default, never automatic.
- Host GoldenGate commands run from `ggsci` (Classic) or `adminclient`
  (Microservices); both authenticate via the credential store (USERIDALIAS /
  wallet). NEVER put a password on the CLI.

Validate first with the matching T1 collector, capture state, then execute one
step at a time, re-checking after each.

---

## gg-install
**Teardown of a GoldenGate process: KILL / DELETE / UNREGISTER / CLEANUP.**
Structural and destructive - removes process definitions and/or registration.
The T2 `process_control` script deliberately refuses these (it only
start/stop/restart).

Approval token required. Pre-state: run `scripts/process_monitor.sh` and save
`INFO ALL` + per-group `INFO ... DETAIL`.

Operator steps (print, do not execute):
1. Stop the process gracefully first (T2): `STOP <group>` (or `STOP <group> !`).
2. KILL only if a process will not stop: `KILL EXTRACT <group>` /
   `KILL REPLICAT <group>` (forcible; loses in-flight context).
3. UNREGISTER an Integrated Extract from the DB (frees the LogMiner capture):
   `UNREGISTER EXTRACT <group> DATABASE` (consult the DBA; this drops the
   capture in `DBA_CAPTURE`).
4. DELETE the process definition: `DELETE EXTRACT <group>` /
   `DELETE REPLICAT <group>`.
5. CLEANUP residual checkpoint table rows / trails as directed by the design.
Post-check: `scripts/process_monitor.sh` confirms the group is gone; confirm the
matching `DBA_CAPTURE` / `DBA_APPLY` row is removed via `sql/process_status.sql`.
Rollback: there is none for DELETE/UNREGISTER - re-ADD + re-instantiate
(see `#initial-load`). Take the pre-state report before proceeding.

---

## initial-load
**Execute the instantiation: run Data Pump (expdp/impdp) and perform the
cutover.** One-way and destructive against the TARGET (it is loaded/overwritten).
The T2 `initial_load_config` script only GENERATES reviewed parfiles + an OBEY
script; running them is here.

Approval token required. Precondition: `sql/initial_load_readiness.sql` has
pinned the instantiation SCN and `sql/supplemental_log_check.sql` shows ready.

Operator steps (print, do not execute):
1. Start the change-sync Extract so changes are captured from the pinned SCN
   onward (use the generated OBEY ordering).
2. Export at the consistent SCN: `expdp parfile=<generated>.par` (FLASHBACK_SCN =
   the pinned instantiation SCN; references `/@<wallet_alias>`).
3. Import into the target: `impdp parfile=<generated>.par`.
4. Start the initial-load / change Replicat with `AFTERCSN <scn>` and
   `HANDLECOLLISIONS` per the generated Replicat parfile; remove
   `HANDLECOLLISIONS` once caught up.
5. Cutover per the migration plan.
Post-check: `scripts/lag_monitor.sh` + `sql/replication_lag.sql` show lag
trending to zero; `scripts/process_monitor.sh` shows Replicat RUNNING, no abend.
Rollback: restore the target from its pre-load backup / restore point; re-pin a
new SCN and regenerate artifacts (T2). The generated artifact set is backed up on
regeneration, so the parfiles themselves are recoverable.

---

## trail-management
**Trail recovery: a still-needed trail was lost, or a process must be
repositioned / re-instantiated.** The T2 `trail_management` script purges ONLY
consumed+aged trails and refuses to delete a still-needed one; crossing that line
(or recovering after it happened) is here.

Approval token required. Pre-state: `INFO REPLICAT <r>, DETAIL` /
`INFO EXTRACT <pump>, DETAIL` to record the current read-checkpoint seqno/RBA.

Operator steps (print, do not execute):
1. If trails are merely backed up, restore them to the trail dir and resume.
2. If a still-needed trail is unrecoverable, reposition the consumer:
   `ALTER REPLICAT <r>, EXTSEQNO <seq>, EXTRBA <rba>` (Classic) to a recoverable
   checkpoint - data between the lost point and here is GONE and must be
   reconciled or re-instantiated.
3. If the gap cannot be reconciled, re-instantiate the affected table(s)/schema
   via `#initial-load`.
4. Going forward, let GoldenGate-managed retention purge trails
   (`PURGEOLDEXTRACTS ... USECHECKPOINTS` / Microservices purge rules) rather
   than manual deletion.
Post-check: `scripts/process_monitor.sh` shows no abend; `scripts/lag_monitor.sh`
catches up; row counts reconcile.
Rollback: none for skipped data - re-instantiation is the recovery path.

---

## logical-repl-troubleshooting
**Repair actions after triage: reposition Extract, SKIPTRANSACTION, repair a
corrupt trail, reinstantiate.** The T1 `logical_repl_healthcheck` collects the
evidence; the FIXES (which discard or replay data) are here.

Approval token required. Precondition: review the triage bundle from
`scripts/logical_repl_healthcheck.sh` (diagnostics + lag + READ-ONLY host INFO).

Operator steps (print, do not execute):
1. ABENDED Replicat on a single bad transaction (e.g. ORA-01403 / ORA-00001 with
   no CDR rule): inspect the discard file; if the txn is safe to skip,
   `SKIPTRANSACTION` then `START REPLICAT <r>` - this PERMANENTLY drops that
   transaction (reconcile the row afterward).
2. Extract reading the wrong point: `ALTER EXTRACT <e>, BEGIN <time>|SCN <scn>`
   (re-mining redo; verify supplemental logging via
   `sql/supplemental_log_check.sql` first).
3. Corrupt trail file: stop the consumer, reposition past the corrupt seqno
   (`ALTER REPLICAT ..., EXTSEQNO/EXTRBA`), regenerate the trail from Extract if
   possible; otherwise treat as `#trail-management` recovery.
4. Persistent divergence / missing rows: reinstantiate the table/schema via
   `#initial-load` (the authoritative re-sync).
5. Add/adjust CDR rules in the Replicat parfile (COMPARECOLS / RESOLVECONFLICT)
   for recurring conflicts; verify with `sql/cdr_status.sql`.
Post-check: `scripts/process_monitor.sh` RUNNING/no abend; `scripts/lag_monitor.sh`
+ `sql/replication_lag.sql` catching up; reconcile affected rows.
Rollback: skipped/forced transactions are not reversible in place - the
re-instantiation path (`#initial-load`) restores a known-good baseline.

> Bidirectional sub-section (active-active triage): if BOTH directions are live and
> you see recurring ORA-00001 / ORA-01403 on apply, the cause is usually (a) a missing
> or wrong CDR rule, or (b) a replication LOOP (changes applied by Replicat are being
> re-captured by the local Extract and echoed back). Confirm loop suppression is in
> place per `#bidirectional-multimaster` step 4 BEFORE adjusting CDR rules: an
> unsuppressed loop looks like a conflict storm that no `RESOLVECONFLICT` rule can
> settle. Verify the in-DB signals with `sql/cdr_status.sql`.

---

## bidirectional-multimaster
**Stand up bidirectional / multi-master (active-active) GoldenGate replication.**
DESTRUCTIVE / structural: you are adding capture+apply in BOTH directions against
LIVE databases, enabling DB-wide supplemental logging, and instantiating each side
from the other. A mis-wired active-active config silently corrupts data via update
loops and unresolved conflicts, so there is **no T1/T2 automation for SETUP** - the
skill only OBSERVES the result (`sql/cdr_status.sql`, lag/heartbeat monitors). This
runbook is the operator-driven setup.

Approval token required. The three failure modes this runbook exists to prevent:
replication **loops** (echo of applied changes), **conflicts** (same row changed on
both sides), and **identity collisions** (sequences/PKs minted independently).

### Pre-flight checklist (verify ALL before step 1)
- [ ] Topology decided: 2-way active-active, or hub/multi-master (N nodes). Name each
      direction's Extract + Replicat (e.g. `EXT_A2B` / `REP_B<-A`, `EXT_B2A` / `REP_A<-B`).
- [ ] Conflict strategy decided PER TABLE: which columns are compared
      (`COMPARECOLS`) and how conflicts resolve (`RESOLVECONFLICT` - typically
      latest-timestamp wins, or trusted-source wins, or per-column delta). A column
      to break ties (e.g. `LAST_UPD_TS`) exists or will be added.
- [ ] Identity collision plan: partitioned sequences (interleaved ranges /
      `START WITH`+`INCREMENT BY` per node) or GUID/site-prefixed keys so the two
      sides never mint the same PK. (23ai: consider site-scoped defaults.)
- [ ] `sql/supplemental_log_check.sql` shows BOTH databases ready (DB force-logging +
      key/UI/FK log groups). CDR needs before-images, so key + changed-column
      supplemental logging is mandatory.
- [ ] GoldenGate credential store (USERIDALIAS / wallet) configured on BOTH hosts.
- [ ] A dedicated GoldenGate apply user exists on EACH side (e.g. `GGADMIN`) - it is
      the user whose changes Replicat applies, and the tag/exclusion key for loop
      suppression. NEVER the application schema.
- [ ] A pre-state snapshot from `scripts/process_monitor.sh` on both sides is saved.

### Operator steps (print, do not execute)
1. Enable Integrated capture/apply prerequisites on BOTH databases (SYSDBA, operator-
   supplied): `ALTER SYSTEM SET ENABLE_GOLDENGATE_REPLICATION=TRUE SCOPE=BOTH;` and
   confirm DB-level supplemental logging
   (`ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;` plus the key/UI/FK groups per the
   pre-flight gate). Re-run `sql/supplemental_log_check.sql` until ready on both.
2. Create/confirm the dedicated apply user on each side and register Integrated
   Extract against its local DB:
   `DBLOGIN USERIDALIAS <alias>` then
   `REGISTER EXTRACT EXT_A2B DATABASE` (side A), `REGISTER EXTRACT EXT_B2A DATABASE`
   (side B). Add each Extract + its trail:
   `ADD EXTRACT EXT_A2B, INTEGRATED TRANLOG, BEGIN NOW` /
   `ADD EXTTRAIL ./dirdat/aa, EXTRACT EXT_A2B` (mirror on side B).
3. Add per-direction Distribution path / pump and the apply Replicat:
   `ADD REPLICAT REP_BfromA, INTEGRATED, EXTTRAIL ./dirdat/aa` (on side B, consuming
   A's trail) and the mirror `REP_AfromB` on side A.
4. **Loop suppression (the critical step).** Each Extract must NOT re-capture the
   changes its local Replicat just applied, or rows ping-pong forever:
   - In EACH Replicat parameter file, tag applied transactions:
     `SETTAG 00` (or a per-site tag) - Integrated Replicat tags by default; make it
     explicit.
   - In EACH Extract parameter file, EXCLUDE the tagged/replicated stream:
     `TRANLOGOPTIONS EXCLUDETAG 00` (skip changes carrying the replication tag) AND/OR
     `TRANLOGOPTIONS EXCLUDEUSER <GGADMIN_apply_user>` /
     `EXCLUDEUSERID <numeric_uid>` so the apply user's changes are never re-captured.
   - Use DISTINCT tags per site in an N-way mesh so each node excludes every other
     node's apply stream.
5. **CDR rule wiring** in EACH Replicat parameter file, per table from the pre-flight
   matrix, e.g.:
   `MAP a.orders, TARGET b.orders,`
   `  COMPARECOLS (ON UPDATE ALL, ON DELETE ALL),`
   `  RESOLVECONFLICT (UPDATEROWEXISTS, (DEFAULT, USEMAX (last_upd_ts))),`
   `  RESOLVECONFLICT (INSERTROWEXISTS, (DEFAULT, USEMAX (last_upd_ts))),`
   `  RESOLVECONFLICT (DELETEROWMISSING, (DEFAULT, DISCARD));`
   Add `MAPEXCEPTION` / a discard file so unresolved conflicts are captured, not lost.
6. **Instantiate each side from the other** (one direction at a time, via
   `#initial-load`): export side A at a pinned SCN, import to side B, start
   `REP_BfromA` with `AFTERCSN <scnA>`; then the reverse for B->A. Bring up the second
   direction only AFTER the first is caught up, to avoid a cold-start conflict storm.
7. Start Extracts then Replicats in both directions and watch closely.

### Post-check
- `scripts/process_monitor.sh` (both hosts): every Extract/Replicat RUNNING, zero
  abend, zero discards accumulating.
- `sql/cdr_status.sql` on both: conflict counters flat or resolving (not climbing);
  no growing unresolved/error backlog.
- `scripts/lag_monitor.sh` + `sql/heartbeat_monitor.sh`: lag trends to zero both ways.
- Loop test: update one row on side A, confirm it lands ONCE on side B and is NOT
  echoed back (no second change event for the same row on A).

### Rollback
- Before catch-over, stop the SECOND direction's Replicat first to collapse to
  one-way; if data has already diverged, the authoritative recovery is to choose a
  trusted source and re-instantiate the other side via `#initial-load`.
- Tearing down a direction's Extract/Replicat is structural -> `#gg-install`
  (KILL/DELETE/UNREGISTER). There is no in-place undo for applied conflicting rows;
  reconcile from the trusted source.
