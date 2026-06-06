# Oracle DBA — Agentic Skills (SUPER library)

**A safety-first, agent-ready toolkit that lets an AI assistant (Claude Code) both _understand_ and _operate_ Oracle Database — natively, on the VM where the database lives.**

It fuses two complementary layers into one installable library:

- 🧠 **Knowledge (the brain)** — 165 source-backed Oracle guidance pages, vendored from Oracle's official [`oracle/skills`](https://github.com/oracle/skills) repo (UPL-1.0).
- 🛠️ **Action (the hands)** — 24 operational DBA domains of *executable*, **tier-gated** automation: 210 Bash + 210 PowerShell scripts, 249 SQL files, deep recovery runbooks, and cron specs.
- 🔌 **Native integration** — wired to Oracle's official **SQLcl MCP** server for in-database work, plus a purpose-built **`oracle-dba-ops` MCP** server for host operations (RMAN, Data Pump, Data Guard, etc.) that SQLcl can't touch.

> The guiding principle: **knowledge tells you _how_ and _why_; action _does_ it — but only under a strict autonomy policy that keeps destructive work human-gated.**

---

## Why this exists

Most "AI + database" integrations give a model raw SQL access and hope for the best. Real DBA work is different: it spans the host (RMAN backups, `dgmgrl` switchovers, `srvctl`, patching), it is high-stakes (a wrong `DROP`/restore is unrecoverable), and it demands judgment. This library encodes that reality:

- Every action is classified **T1 / T2 / T3** and the harness *enforces* what an agent may do autonomously.
- In-database access flows through Oracle's own SQLcl MCP server (least-privilege user, wallet creds, full audit trail) — not ad-hoc connections.
- Host operations flow through a guarded gateway that refuses shell injection and never auto-runs destructive/recovery steps.
- The knowledge layer carries Oracle's own agent-safety patterns (pre-flight checks, idempotency, `DBMS_ASSERT`) so the agent reasons correctly *before* it acts.

---

## The autonomy model (the heart of it)

| Tier | Meaning | Examples | Agent behavior |
|------|---------|----------|----------------|
| **T1** | Observe (read-only) | health checks, AWR/ASH, space/lag/lock reports, status | **Self-executes freely** |
| **T2** | Reversible / low blast-radius | scheduled backups, `CONFIGURE`, gather stats, Data Pump export, restore-point create | Self-executes **only** with `--dry-run` by default + structured logging + a postcheck; explicit `--execute` to act |
| **T3** | Destructive / recovery / HA / structural | restore/recover, PITR/TSPITR, switchover/failover, `DROP`/`TRUNCATE`, patch apply, TDE key ops, decommission | **Never self-executes.** Requires a human approval token **and** defaults to emitting a runbook of exact commands |

This mirrors Oracle's own published guidance for LLM database access: **least-privilege user (never SYS/SYSTEM), sanitized non-prod first, audit everything, never enable auto-approve.** *When in doubt, runbook.*

---

## Architecture

```
                          ┌───────────────────────────────────────────┐
   Claude Code   ───stdio─▶│ 1) sqlcl  (Oracle official · sql -mcp)      │  in-DB SQL / PL-SQL
   (oracle-dba-   │        │    run-sql · connect · list-connections     │  via least-priv dba_ai_conn
    super skill)  │        │    restrict level 4 (no host commands)       │  auto-audit: DBTOOLS$MCP_LOG
                  │        └───────────────────────────────────────────┘
                  │        ┌───────────────────────────────────────────┐
                  └─stdio─▶│ 2) oracle-dba-ops  (this repo · Python)      │  RMAN · Data Pump · dgmgrl
                           │    tier-aware gateway to the action scripts  │  srvctl · AHF · recovery · OS
                           └───────────────────────────────────────────┘
                                            │ resolves <domain>/scripts/<action>, reads its
                                            │ # TIER: banner, enforces dry-run/execute/approval
                                            ▼
            24 action domains  ──sources──▶  _common/ (connect_db · log_event · require_dry_run
            (.sh / .ps1 / .sql + runbooks)                · require_approval_token · pre/postcheck)
```

- **In-database** work → the **official SQLcl MCP server** (`sql -mcp`, SQLcl 25.2+). It owns the connection, resolves wallet credentials, and auto-tags AI sessions (`V$SESSION.MODULE/ACTION`, `/* LLM in use */`) into `DBTOOLS$MCP_LOG`.
- **Host/OS** work → the **`oracle-dba-ops` MCP server** (`mcp-server/`), because SQLcl defaults to restrict level 4 and cannot run host commands. It is a *typed, tier-aware gateway* to the vetted action scripts — it never improvises shell commands.

See [`references/INTEGRATION-PLAYBOOK.md`](references/INTEGRATION-PLAYBOOK.md) for the full architecture and [`knowledge/sqlcl/sqlcl-mcp-server.md`](knowledge/sqlcl/sqlcl-mcp-server.md) for the authoritative SQLcl-MCP reference.

---

## Repository layout

```
.
├── SKILL.md                 # master router: knowledge vs action (the skill entry point)
├── README.md · LICENSE · NOTICE.md
├── INSTALL.md · MANIFEST.md
├── install.sh / install.ps1 # one-step install + validation suite (npx-skills style)
├── _common/                 # shared harness: lib.sh, lib.ps1, conventions
├── bootstrap/               # VM setup: bootstrap.sh, bootstrap.ps1 (verify + register MCPs)
├── mcp-server/              # oracle-dba-ops guarded MCP server (Python) + selftest.py
├── references/              # INTEGRATION-PLAYBOOK.md, KNOWLEDGE-MAP.md
├── knowledge/               # 165 vendored Oracle guidance files (UPL-1.0) — the "brain"
└── <24 action domains>/     # e.g. backup-and-recovery/, rac-high-availability/ … — the "hands"
    └── <domain>/
        ├── SKILL.md          # Scope & risk-map table (Task | Level | Tier | Mechanism | Idempotent)
        ├── scripts/*.{sh,ps1} (+ checks/)   # tier-gated, idempotent, dry-run-default
        ├── sql/*.sql                         # run via SQLcl MCP
        ├── references/runbooks.md            # deep T3 runbooks (human-executed)
        ├── references/version-notes.md       # 19c vs 23ai/26ai deltas
        └── cron/                             # crontab.d + Task Scheduler XML
```

### The 24 action domains

| Domain | Domain | Domain |
|--------|--------|--------|
| `provisioning-installation-configuration` | `user-role-access-management` | `monitoring-alerting` |
| `space-storage-management` | `backup-and-recovery` | `performance-tuning-diagnostics` |
| `patching-upgrades` | `rac-high-availability` | `data-guard-disaster-recovery` |
| `goldengate-replication` | `cloning-refresh-migration` | `multitenant-cdb-pdb` |
| `job-scheduling-automation` | `routine-maintenance` | `security-encryption-auditing` |
| `networking-connectivity` | `flashback-technologies` | `capacity-planning-reporting` |
| `incident-problem-management` | `exadata-engineered-systems` | `advanced-features` |
| `enterprise-manager-oem-tooling` | `cloud-autonomous-oci` | `decommissioning-lifecycle-end` |

### Knowledge categories (`knowledge/`)

`agent/` (agent-safety patterns) · `admin/` · `appdev/` · `architecture/` · `backup-recovery/` · `containers/` · `design/` · `devops/` · `features/` · `frameworks/` · `migrations/` (from PostgreSQL/MySQL/SQL Server/Mongo/Snowflake/…) · `monitoring/` · `ords/` · `performance/` · `plsql/` · `security/` · `sql-dev/` · `sqlcl/`.
[`references/KNOWLEDGE-MAP.md`](references/KNOWLEDGE-MAP.md) bridges each action domain to its relevant knowledge pages.

---

## Quick start

### 1. Install the skill

```bash
cp -r oracle-dba-super ~/.claude/skills/          # user-global
# or: cp -r oracle-dba-super .claude/skills/       # project-local
```

### 2. Prerequisites on the VM

- **SQLcl 25.2+** and **JRE 17 or 21** (SQLcl MCP requirements)
- **Python 3** (for the `oracle-dba-ops` MCP server — stdlib only, no pip installs)
- **Claude Code**, and a **least-privilege** DB user for AI access (never SYS/SYSTEM)

### 3. Bootstrap + register both MCP servers (dry-run first)

```bash
# Linux/macOS
./bootstrap/bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp            # preview
./bootstrap/bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp --execute  # apply
```
```powershell
# Windows
./bootstrap/bootstrap.ps1 -SqlclBin C:\sqlcl\bin\sql.exe -RegisterMcp -Execute
```

Save the least-privilege connection yourself (the bootstrap never takes a password):

```sql
sql /nolog
SQL> conn -save dba_ai_conn -savepwd <DBA_AI_USER>/<pwd>@//<host>:1521/<service>
```

### 4. Install + validate in one step

```bash
./install.sh --register-mcp            # install, register MCPs, run the validation suite
./install.sh --validate-only           # just re-run validation
```

See [`INSTALL.md`](INSTALL.md) for the full VM walkthrough and the "validate on non-prod first" guidance.

---

## The `oracle-dba-ops` MCP server

A pure-stdlib Python 3 stdio MCP server (`mcp-server/oracle_dba_ops_mcp.py`) — zero dependencies, runs anywhere Python 3 does.

**Generic gateway tools:** `list_domains`, `list_actions`, `describe_action`, `read_runbook`, `run_action`.
**Named convenience tools:** `rman_backup` (full/incremental/archivelog), `backup_status`, `dataguard_status`, `db_health`, `tablespace_usage`, `alert_log_scan`, `blocking_locks`, `perf_triage`, `audit_report`, `datapump_export`, `crosscheck_delete`, `gather_stats`, `recompile_invalid`.

Every call reads the target script's `# TIER:` banner and enforces the policy automatically. Hardening: `shell=False`, shell-metacharacter rejection, path-traversal containment, structured logging; credentials are never handled here.

```bash
# register manually
claude mcp add oracle-dba-ops python3 /path/to/oracle-dba-super/mcp-server/oracle_dba_ops_mcp.py
# self-test (no database required) — drives the live server over JSON-RPC
python3 mcp-server/selftest.py        #  ->  15 passed, 0 failed
```

More: [`mcp-server/README.md`](mcp-server/README.md).

---

## Validation status

| Gate | Result |
|------|--------|
| `bash -n` over all action + bootstrap scripts | ✅ all pass |
| PowerShell parse over all `.ps1` | ✅ all pass |
| `.sh` / `.ps1` parity | ✅ no orphans |
| `oracle-dba-ops` MCP self-test | ✅ **15/15** |
| `install.* --validate-only` | ✅ **PASS** |
| Deep T3 runbooks present per domain | ✅ |

> **Not yet done:** these are syntactically and protocol-validated, but **not yet run against a live Oracle database.** On a non-prod VM, run T1 (read-only) first, then T2 in `--dry-run`, before trusting anything. The `oracle-dba-ops` `run_action` tool executes the real scripts there.

---

## Safety & governance

- **Least-privilege, wallet-backed** DB user (`dba_ai_conn`); credentials never appear in argv/env/files.
- **Tiered autonomy** enforced in the `_common` harness *and* the MCP gateway.
- **T3 is runbook + human approval token** — the gateway refuses to auto-execute destructive/recovery work even with a token.
- **Auditability:** SQLcl auto-logs AI activity (`DBTOOLS$MCP_LOG`, `V$SESSION` tagging); the ops server emits structured logs.
- **Injection-hardened** host gateway (OWASP MCP05 / CWE-78): direct `spawn`, no shell, metacharacter + traversal rejection.

---

## Attribution & license

- Original work (everything outside `knowledge/`) — **MIT**, see [`LICENSE`](LICENSE).
- `knowledge/` — vendored from [`oracle/skills`](https://github.com/oracle/skills), **UPL-1.0**, Copyright © 2025 Oracle and/or its affiliates. See [`NOTICE.md`](NOTICE.md) and `knowledge/UPL-LICENSE.txt`.
- Oracle, SQLcl, RMAN, Data Guard, GoldenGate, Exadata, Autonomous Database and related marks are trademarks of Oracle and/or its affiliates, used for identification only. **This project is not affiliated with or endorsed by Oracle.**

To refresh the vendored knowledge:
```bash
git clone --depth 1 https://github.com/oracle/skills.git /tmp/oracle-skills
cp -r /tmp/oracle-skills/db/. knowledge/   # keep NOTICE.md + knowledge/UPL-LICENSE.txt
```

---

## Roadmap

- [x] 24 executable, tier-gated action domains + shared harness
- [x] Vendored Oracle knowledge base + knowledge↔action bridge
- [x] Native two-MCP integration (SQLcl + custom `oracle-dba-ops`) + VM bootstrap
- [x] MCP server self-test + install/validate tooling
- [ ] Validate against a live non-prod database (T1 → T2 dry-run → T2 execute)
- [ ] Expand named MCP tools per domain as usage patterns emerge
- [ ] Periodic upstream re-sync of `knowledge/`

---

*Built with care for safety. Use against production only after validating on non-prod, and keep T3 operations human-approved.*
