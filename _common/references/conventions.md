# Oracle DBA skill conventions (canonical — follow verbatim)

This is the contract every `oracle-dba-<domain>` skill author MUST follow. It is
owned by `oracle-dba-common`. When in doubt, runbook.

Target environment (ground truth):
- OS: Linux (`.sh`) AND Windows (`.ps1`) — both for every OS-level task.
- Oracle: 19c and 23ai, Enterprise Edition. Topology: single_instance and Data Guard. On-prem.
- In-DB: SQLcl MCP server, saved named connection `dba_ai_conn`.
- Secrets: Oracle Wallet / external password store. Never plaintext.

---

## 1. Directory layout for a domain skill

```
.claude/skills/oracle-dba/<domain>/
  SKILL.md                       # uses the canonical template below
  scripts/
    <task>.sh                    # Linux
    <task>.ps1                   # Windows (behaviour-equivalent)
  references/
    runbooks.md                  # Tier-3, PRINT-only command runbooks
    version-notes.md             # 19c vs 23ai deltas
  sql/
    <task>.sql                   # SQLcl scripts run via @ through dba_ai_conn
```

`_common` (this skill) holds `SKILL.md`, `scripts/lib.sh`, `scripts/lib.ps1`,
`references/conventions.md`. Every other skill imports it.

---

## 2. Canonical SKILL.md template (copy this structure)

```markdown
---
name: oracle-dba-<domain>
description: >
  Pushy trigger description for the <domain> domain. State exactly when to invoke,
  what tasks it covers, and that it follows oracle-dba-common contracts
  (dba_ai_conn, wallet secrets, dry-run defaults, tier gating).
---
# Oracle DBA - <Domain>

## Scope & risk map
| Task | Level | Tier | Mechanism (sql/script/runbook path) | Idempotent? |
|------|-------|------|-------------------------------------|-------------|
| ...  | ...   | T1/T2/T3 | scripts/<task>.sh / sql/<x>.sql / references/runbooks.md#<anchor> | yes/no |

## Preconditions
- SQLcl MCP connection `dba_ai_conn` reachable (wallet-backed; never SYS/SYSTEM unless a runbook needs SYSDBA).
- Secrets resolve from the Oracle Wallet. No plaintext anywhere.
- Helpers sourced from `_common/scripts/lib.sh` / `lib.ps1`.

## Procedures
For each task:
- **Trigger**: when to run.
- **Precheck**: `precheck ...` (read-only guard).
- **Action**: link to `scripts/<task>.sh` / `.ps1` (no long inline code here).
- **Postcheck**: `postcheck ...` (verify goal achieved).
- **Rollback note**: how to reverse / where the restore point or backup is.

## Tier-3 runbooks
See `references/runbooks.md`. These PRINT exact commands for a human operator and
NEVER self-execute. Gated by `require_approval_token`.
```

Rules for the template:
- `description` must be pushy and trigger-oriented.
- The risk map table is mandatory and must list EVERY task with its tier.
- Procedures reference scripts by path; do not paste long scripts into SKILL.md.
- Keep SKILL.md focused; push detail into `references/` and `scripts/`.

---

## 3. Naming rules

- Skill name: `oracle-dba-<domain>` (lowercase, hyphenated), e.g. `oracle-dba-backup`.
- `<skill>` in log paths = the domain segment only (`backup`, `recovery`, `patching`).
- Scripts: `<task>.sh` / `<task>.ps1`, same basename for the OS pair.
- SQL: `<task>.sql` (or `<task>_<detail>.sql`).
- Task ids in logs: short, hyphenated, stable (e.g. `nightly-l0`, `crosscheck-prune`).
- Runbook anchors in `runbooks.md`: `#<task>` matching the risk-map row.

---

## 4. Idempotency rules

Every script MUST be safely re-runnable:
- Detect "already done" and exit `0` with `outcome=noop` (do NOT re-do work or error).
  Examples: backup config already matches desired -> noop; restore point already
  exists -> noop; export dump already present for today -> noop.
- Never assume a clean slate. Check current state first (often in `precheck`).
- Mutating steps must be guarded so a second run does not double-apply.
- Creating directories, log files, configs: use create-if-missing semantics.

---

## 5. Risk-tier banner format

First line after the shebang/header of every `.sh`/`.ps1`:

```
# TIER: <T1|T2|T3> | <OBSERVE|REVERSIBLE|DESTRUCTIVE> | <mechanism note>
```

Examples:
```
# TIER: T1 | OBSERVE | read-only health report
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
# TIER: T3 | DESTRUCTIVE | runbook-only ; require_approval_token ; never self-executes
```

At runtime also call `print_banner` / `Write-Banner` to echo it to stderr, and the
tier appears in every `log_event` line as `tier=`.

---

## 6. Autonomy tiers (max self-execute = T2)

| Tier | Class | Self-execute? | Guards |
|------|-------|---------------|--------|
| T1 | Observe (read-only): monitoring, health/space/AWR, backup status | Yes, freely | logging |
| T2 | Reversible: scheduled backups, RMAN CONFIGURE, crosscheck+delete within retention, Data Pump export, create restore point, gather stats | Yes, gated | `--dry-run` default, `--execute` to act, full logging, postcheck |
| T3 | Destructive/recovery/HA/structural: any restore/recover (PITR, media, TSPITR, block, DR, cross-platform), Flashback Database, switchover/failover, drops | NEVER | `require_approval_token` + emit runbook |

If a task cannot be made safe at or below T2, downgrade it to a runbook.

---

## 7. Dry-run convention (T2+)

- `--dry-run` is the DEFAULT for every T2+ script. With no flags, the script
  previews intended actions and changes NOTHING.
- `--execute` is required to actually act.
- Wire it with `require_dry_run "$@"` / `Require-DryRun $args`, then branch on
  `$ODB_DRY_RUN`:
  - `true`  -> print intended commands, log `outcome=noop` or a preview event, exit 0.
  - `false` -> run precheck -> act -> postcheck.
- When a step cannot be meaningfully previewed, stop with
  `guard_blocked_dry_run` / `Block-DryRun` (exit `EX_DRYRUN_GUARD`=5).

---

## 8. Approval-token convention (T3)

- T3 actions NEVER self-execute. Default behaviour is to PRINT a runbook.
- Gate the action with `require_approval_token <skill> <task> <runbook_path> [token]`
  / `Require-ApprovalToken -Skill -Task -RunbookPath -Token`.
- The operator supplies a real change ticket/token via `--token <TICKET>` or env
  `ODB_APPROVAL_TOKEN`. Placeholders (empty/`TODO`/`CHANGE_ME`/`none`) are rejected.
- On rejection: print the runbook pointer, log `outcome=blocked`, exit
  `EX_APPROVAL`=6.
- Never log the token value itself.
- SYSDBA is a T3 exception path: only inside a runbook that explicitly states it,
  supplied interactively by the operator — never the default, never auto.

---

## 9. Shared helpers (do not reinvent)

Source from `_common`:
- Bash: `. "$(dirname "$0")/../../_common/scripts/lib.sh"`
- PowerShell: `. "$PSScriptRoot/../../_common/scripts/lib.ps1"`

| Helper | Purpose |
|--------|---------|
| `connect_db` / `Connect-Db` | open SQLcl via saved `dba_ai_conn` (wallet); refuses plaintext creds |
| `log_event` / `Write-LogEvent` | structured key=value log line to canonical path; redacts secrets |
| `emit_metric` / `Emit-Metric` | append a metric event |
| `require_dry_run` / `Require-DryRun` | enforce dry-run default; set `$ODB_DRY_RUN` |
| `guard_blocked_dry_run` / `Block-DryRun` | stop a non-previewable mutating step |
| `require_approval_token` / `Require-ApprovalToken` | T3 gate; print runbook if no valid token |
| `precheck` / `Invoke-Precheck` | read-only guard before acting |
| `postcheck` / `Invoke-Postcheck` | verify the action achieved its goal |
| `print_banner` / `Write-Banner` | echo the tier banner at runtime |

The `.sh` and `.ps1` for the same task MUST be behaviour-equivalent.

---

## 10. Structured logging + exit codes

Log line format:
```
ts=<ISO8601-UTC> skill=<skill> task=<task> tier=<T1|T2|T3> dry_run=<true|false> outcome=<ok|noop|fail|blocked> [k=v ...] msg="..."
```

Canonical log paths:
- Linux:   `/var/log/oracle-dba/<skill>/<skill>.log`
- Windows: `C:/ProgramData/oracle-dba/logs/<skill>/<skill>.log`

Exit codes (named constants exported by the helper libs):

| Code | Name | Meaning |
|------|------|---------|
| 0 | OK | success or idempotent no-op |
| 1 | ERR_GENERAL | unclassified failure |
| 2 | ERR_USAGE | bad/missing args |
| 3 | ERR_PRECHECK | precheck failed; not attempted |
| 4 | ERR_CONNECT | could not open `dba_ai_conn` |
| 5 | ERR_DRYRUN_GUARD | T2+ invoked without `--execute` |
| 6 | ERR_APPROVAL | T3 invoked without valid token |
| 7 | ERR_POSTCHECK | action ran but verification failed |
| 8 | ERR_SECRET | plaintext-secret detected / wallet resolution failed |

Non-zero on failure. Never swallow errors. Resolve creds from the wallet only.

---

## 11. Version notes (19c vs 23ai)

Record any behavioural delta between Oracle 19c and 23ai in your skill's
`references/version-notes.md` (syntax changes, deprecated views/params, new
defaults, feature availability). SQL/RMAN must run on BOTH editions; if a
construct differs, branch on version or document the per-version command in the
runbook.
