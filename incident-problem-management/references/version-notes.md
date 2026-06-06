# Incident & Problem Management - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the incident-and-problem-management skill — triage /
acknowledgment / escalation, ORA-error diagnosis, hang/deadlock analysis, diagnostic
collection (AHF/TFA), Oracle SR logging, KEDB documentation, incident investigation, and
the Tier-3 runbooks (service restart, hang/deadlock resolution, RCA, ORA-00600/07445
analysis, working an SR, war-room). All SQL / host commands in this skill are written to
run on BOTH releases; where behaviour differs the wrapper either branches or the operator
follows the per-version note below. Per `_common/references/conventions.md` section 11,
record any new per-version branch here.

## At-a-glance summary

- **The diagnostic views are version-neutral.** Every `V$DIAG_ALERT_EXT`,
  `V$DIAG_INCIDENT`, `V$DIAG_INFO`, `V$SESSION`, `V$LOCK`, `V$WAIT_CHAINS`,
  `V$ACTIVE_SESSION_HISTORY`, `V$INSTANCE`, `V$DATABASE`, `V$PARAMETER`, `V$SQL` query
  in this skill runs unchanged on 19c and 23ai; no version branching is needed in the
  read-only diagnosis family.
- **ADR / `adrci` / IPS incident packaging are identical** — same `show incident`,
  `ips create/generate package`, same ORA-00600/07445 problem-key grouping.
- **AHF is the modern umbrella for TFA** on both releases (>= 19c ships/recommends AHF).
  The wrappers prefer `ahf` and fall back to `tfactl`; `diagcollect` verb is the same.
- **`srvctl` / `crsctl` / `lsnrctl` / OPatch / datapatch** syntax used here is unchanged
  19c → 23ai. The only structural difference is the management model (Grid vs none).
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. `V$PDBS` is harmlessly empty on a
  19c non-CDB and populated on a CDB on both releases.

(Detailed per-family tables follow.)

## Read-only diagnosis (triage, ORA-error, hang/deadlock, investigation)

Scope: `scripts/incident_triage.{sh,ps1}` + `sql/incident_triage.sql`,
`scripts/ora_error_diagnose.{sh,ps1}` + `sql/ora_error_diagnose.sql`,
`scripts/hang_deadlock_analyze.{sh,ps1}` + `sql/hang_deadlock_analyze.sql`,
`scripts/incident_investigation.{sh,ps1}` + `sql/incident_investigation.sql`,
`sql/sr_config_facts.sql`. All run on 19c and 23ai EE.

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$DIAG_ALERT_EXT` (alert log as a view) | Present | Present | Same alert-log scans / `message_level` / `originating_timestamp` parse; no branch. |
| `V$DIAG_INCIDENT` / `V$DIAG_INFO` (ADR incidents + homes) | Present | Present | Same open-incident counts and ADR-home lookup. |
| `V$SESSION` (`blocking_session`, `seconds_in_wait`, `last_call_et`, `wait_class`, `sql_id`) | Present | Present | Same blocking-tree `CONNECT BY` and waiter queries. |
| `V$LOCK` / `DBA_OBJECTS` join for held/requested lock | Present | Present | Same lock-wait report. |
| `V$WAIT_CHAINS` (Hang Manager source) | Present | Present | Referenced in `#hang-deadlock` as the least-invasive first look on both. |
| `V$ACTIVE_SESSION_HISTORY` (ASH) | Present (Diagnostics Pack) | Present (Diagnostics Pack) | Investigation/war-room ASH sections; degrade gracefully if unlicensed. Same columns. |
| `FETCH FIRST n ROWS ONLY` row-limit syntax | Supported (12c+) | Supported | Used throughout; no rownum fallback needed. |
| `NUMTODSINTERVAL` / `INTERVAL` literals for time windows | Supported | Supported | Same window arithmetic in triage/investigation. |
| ORA-00600 first-argument / ORA-07445 function as the MOS key | Same concept | Same concept | `ora_error_diagnose` flags internal errors and routes to `#ora-600-7445` on both. |
| Hang Manager auto-resolution (RAC, and single-instance hang detection) | Present | Present (continued/improved) | Operationally transparent; a hang may already be acted on before the operator dumps. Note observed behaviour per release. |

## Diagnostic collection (AHF / TFA)

Scope: `scripts/collect_diagnostics.{sh,ps1}`.

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Autonomous Health Framework (`ahf`) as the umbrella for TFA/orachk/exachk | Available (recommended; replaces standalone TFA) | Available | Wrapper prefers `ahf`, falls back to `tfactl`. |
| `tfactl diagcollect -last <t> -tag <t> -z <zip> -repository <dir>` | Supported | Supported | Same `diagcollect` invocation on both; `-components` passthrough. |
| AHF/TFA install owner (root / grid / oracle) runs the CLI; no DB creds | Same | Same | No DB credentials used; host op (cannot route through SQLcl MCP). |
| ADR `adrci` manual IPS packaging fallback (`ips create/generate package`) | Supported | Supported | Documented in `#ora-600-7445` as the manual alternative on both. |

## Host actions in the Tier-3 runbooks (restart, kill, OPatch)

Scope: `references/runbooks.md` (`#service-restart`, `#hang-deadlock`, `#working-sr`).

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `srvctl stop/start/relocate database\|instance\|service\|listener` | Supported (Grid Infra) | Supported | Identical syntax; 23ai single-instance may run WITHOUT Grid (use the `sqlplus AS SYSDBA` path B instead of `srvctl`). |
| `crsctl stop/start/check crs` (clusterware) | Supported | Supported | Node-level outage; identical. Deeper clusterware RCA belongs to the HA skill. |
| `SHUTDOWN IMMEDIATE` / `STARTUP` / `SHUTDOWN ABORT` (sqlplus AS SYSDBA) | Supported | Supported | Same; prefer IMMEDIATE, ABORT only if IMMEDIATE hangs (crash recovery follows on both). |
| `ALTER SYSTEM KILL SESSION 'sid,serial#[,@inst]' [IMMEDIATE]` | Supported | Supported | RAC `@inst_id` form valid on both; IMMEDIATE rolls back at once. |
| `ALTER SYSTEM CANCEL SQL 'sid,serial#[,@inst][, sql_id]'` (cancel a call without killing the session) | Supported (since 18c) | Supported | War-room least-invasive option on both releases. |
| `ORADEBUG HANGANALYZE` / `DUMP SYSTEMSTATE 266` (sqlplus -prelim as sysdba) | Supported | Supported | Same dump levels; use `-prelim` when normal connect hangs. |
| `OPatch apply/rollback` + `datapatch -verbose` | Supported | Supported | Mechanics owned by the patching skill; sequencing identical. |
| PDB auto-open after CDB restart via saved state (`ALTER PLUGGABLE DATABASE ... SAVE STATE`) | Supported (multitenant) | Supported (CDB-only) | After a `#service-restart`, verify PDBs opened; save state if not (multitenant skill). |

## Ledger / KEDB / SR documentation

Scope: `scripts/escalate_incident.{sh,ps1}`, the acknowledgment path of
`scripts/incident_triage.{sh,ps1}`, `scripts/sr_log.{sh,ps1}`,
`scripts/kedb_document.{sh,ps1}`, `references/kedb.md`.

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Incident ledger / KEDB / SR register are LOCAL files (TSV / markdown) | n/a (no Oracle dependency) | n/a | Version-agnostic; reversible file writes gated at T2 (`--dry-run` default). |
| `sql/sr_config_facts.sql` config facts: `V$VERSION`, `V$INSTANCE.version`, `V$DATABASE` (platform/role/cdb), `DBA_REGISTRY_SQLPATCH`, `V$PDBS` | Present | Present | Same SR config-facts query; `cdb` column and `V$PDBS` behave per CDB/non-CDB note above. |
| `DBA_REGISTRY_SQLPATCH` (datapatch/applied-patch registry) | Present (12.2+) | Present | Same patch-level read for the SR draft. |

## Deprecations / desupport relevant to incident management (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB; all work
  targets the container `dba_ai_conn` selects. `V$PDBS` empty on a 19c non-CDB is handled.
- **Standalone TFA → AHF.** AHF is the supported delivery for TFA/orachk on both releases;
  the wrappers prefer `ahf` and fall back to `tfactl` for older layouts.
- **`orakill` (Windows) is legacy** — prefer `ALTER SYSTEM KILL SESSION` first on both
  releases; `orakill` only as an OS-level last resort (documented in `#hang-deadlock`).
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c→23ai jump are used
  by this skill; all queries target objects present in both.

## General

- All `V$` / `DBA_*` objects and `FETCH FIRST n ROWS ONLY` / `INTERVAL` constructs used
  here are present and behave identically on both releases.
- ASH-based sections (investigation, war-room, RCA AWR/ASH) require the **Diagnostics
  Pack** on both releases; they degrade gracefully and are flagged where used.
- Any future per-version branch should be added to the relevant wrapper and noted here,
  per `_common/references/conventions.md` section 11.
