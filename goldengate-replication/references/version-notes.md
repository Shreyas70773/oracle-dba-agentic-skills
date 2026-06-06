# GoldenGate / Replication - 19c vs 23ai version notes

Behavioural deltas relevant to THIS domain. SQL/RMAN/ggsci constructs must run on
BOTH Oracle DB 19c and 23ai, EE; where they differ, branch on version or document
the per-version command in `runbooks.md`. (GoldenGate release - 19c "Classic"
vs 21c+ "Microservices/MA" - is orthogonal to the DB version; both DB versions
are reached by either GG release. The wrappers auto-detect GG mode via `--mode`.)

## Quick matrix

| Area | Oracle DB 19c | Oracle DB 23ai | Action in this skill |
|------|---------------|----------------|----------------------|
| Capture/apply mode | Integrated Extract / Integrated Replicat the default; Classic capture deprecated | Integrated only; Classic capture removed | SQL targets DBA_CAPTURE / DBA_APPLY / V$GOLDENGATE_* (present in both); no Classic-capture views |
| Heartbeat (ADD HEARTBEATTABLE) | GGS_HEARTBEAT / GGS_HEARTBEAT_HISTORY + GG_LAG / GG_HEARTBEAT views | same views; finer-grained columns possible | `heartbeat_status.sql` selects only the stable column set; tolerate extra cols |
| Conflict Detection & Resolution | COMPARECOLS / RESOLVECONFLICT in Replicat parfile; DBA_APPLY_* conflict views | same surface; auto-CDR conveniences may differ | `cdr_status.sql` reads only the in-DB CDR signals common to both |
| Supplemental logging | DB- and table-level; ALL/PRIMARY KEY/UNIQUE/FK log groups | same semantics; some defaults tightened | `supplemental_log_check.sql` checks readiness, not how it was enabled |
| Instantiation SCN | CURRENT_SCN / DBMS_FLASHBACK; AFTERCSN + HANDLECOLLISIONS | same; CURRENT_SCN unchanged | `initial_load_readiness.sql` uses version-agnostic SCN capture |
| Materialized-view refresh (per-MV) | `DBMS_MVIEW.REFRESH`; `DBA_MVIEWS`, `DBA_MVIEW_ANALYSIS`, `DBA_MVIEW_LOGS` | same packages/views; refresh-stats views may add columns | `mview_status.sql` / `mview_refresh.sql` use the common `DBMS_MVIEW` API (identical) |
| Refresh GROUPS (legacy Advanced Replication) | `DBMS_REFRESH` + `DBA_RGROUP` / `DBA_RCHILD` / `DBA_MVIEW_REFRESH_TIMES` present | **DESUPPORTED**: `DBMS_REFRESH` and the refresh-group dictionary may be ABSENT | NOT identical — `mview_refresh.sql` probes `DBMS_REFRESH`: uses it on 19c, else falls back to per-member `DBMS_MVIEW.REFRESH`; `mview_status.sql` guards `DBA_RGROUP`/`DBA_RCHILD`/`DBA_MVIEW_REFRESH_TIMES` and prints a NOTE when absent |

## Detail

### Capture / Replicat mode
- 19c: Integrated Extract and Integrated Replicat are the recommended/default
  configuration; Classic capture is deprecated. In-DB they surface through
  `DBA_CAPTURE`, `DBA_APPLY`, `V$GOLDENGATE_CAPABILITIES`, `V$GOLDENGATE_*`.
- 23ai: Classic capture is removed; Integrated is the only path. The same
  dictionary views apply, so `process_status.sql` / `replication_lag.sql` work
  unchanged. Do NOT add Classic-capture-only queries (would fail on 23ai).

### Heartbeat
- Both versions support the automatic heartbeat. The seed/history tables and the
  GG_LAG / GG_HEARTBEAT views are stable across 19c and 23ai. 23ai may expose
  additional latency columns - select an explicit, minimal column list so a new
  column never breaks the parse.

### CDR (bidirectional / multi-master)
- Resolution rules live in the Replicat parameter file on the host (COMPARECOLS /
  RESOLVECONFLICT) in BOTH versions; the DB only exposes conflict counters /
  error signals. 23ai may add automatic-CDR conveniences - the skill reports the
  common in-DB signals and defers rule definition to the host parfile (runbook).

### Supplemental logging
- Semantics (DB-level force logging, table-level log groups for key and
  before-image columns) are identical. 23ai tightens some defaults; the readiness
  GATE only verifies the current state, so it is version-agnostic. Enabling
  logging (ALTER DATABASE / ADD SUPPLEMENTAL LOG) is performed from a runbook.

### Initial load / instantiation
- `CURRENT_SCN` capture, `AFTERCSN`, and `HANDLECOLLISIONS` behave the same.
  Data Pump (`expdp`/`impdp`) parfiles reference a wallet TNS alias (`/@<alias>`)
  on both versions. No version branch needed in `initial_load_config`.

### Materialized-view replication
- **Per-MV refresh (`DBMS_MVIEW.REFRESH`) IS unchanged across 19c and 23ai.** The
  `DBA_MVIEWS`, `DBA_MVIEW_ANALYSIS`, and `DBA_MVIEW_LOGS` views exist in both; 23ai may
  add refresh-statistics columns, so queries pin an explicit column list. The `--mviews`
  path of `mview_refresh.sql` is therefore the same payload on both versions.
- **Refresh GROUPS (`DBMS_REFRESH` + `DBA_RGROUP` / `DBA_RCHILD` /
  `DBA_MVIEW_REFRESH_TIMES`) are NOT identical.** This is the legacy Advanced-Replication
  API and is **desupported on 23ai** — the package and/or the dictionary views may be
  absent. The shipped SQL does NOT assume it exists:
    * `mview_refresh.sql` (GROUP branch) probes `ALL_OBJECTS` for `SYS.DBMS_REFRESH`. If
      present (19c) it calls `DBMS_REFRESH.REFRESH`; if absent (23ai) it transparently
      iterates `DBMS_MVIEW.REFRESH` over the group's member MVs resolved from
      `DBA_RCHILD`, and raises a clear, runbook-pointing error only if neither path
      resolves any members. This keeps the documented `--group` flow valid on both
      editions instead of failing under `WHENEVER SQLERROR EXIT FAILURE`.
    * `mview_refresh.sh`'s GROUP precheck probes `DBA_RGROUP` before querying it and
      falls back to a `DBA_RCHILD` member check on 23ai.
    * `mview_status.sql` guards the `DBA_RGROUP` / `DBA_RCHILD` / `DBA_MVIEW_REFRESH_TIMES`
      sections (and the `refresh_group_count` KEYVAL, which becomes `-1` when the view is
      unavailable) so an absent view reports a NOTE rather than ORA-00942.
  On 23ai, prefer the `--mviews` path (explicit member list) over `--group`.

> Rule of thumb: for this domain the ONLY hard 19c-vs-23ai fork in the shipped SQL is
> the legacy refresh-GROUP / `DBMS_REFRESH` path (desupported on 23ai), which the MV
> scripts handle by probing the dictionary at runtime and falling back to `DBMS_MVIEW`.
> The other removed capability (Classic capture in 23ai) is already avoided by targeting
> Integrated-only dictionary views. If a future construct diverges, follow the same
> pattern — probe `ALL_OBJECTS`/`ALL_VIEWS` (or branch on `V$INSTANCE.VERSION_FULL`) and
> degrade to a NOTE, or document both forms in the runbook — rather than embedding a
> version-specific command that ORA-errors on one edition in a T1/T2 script.
