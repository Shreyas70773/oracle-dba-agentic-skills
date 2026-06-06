# oracle-dba-super — INSTALL & VM Setup

This SUPER library is designed to run **natively on a database VM** (or any host with the DB
reachable) through Claude Code, combining executable action skills with vendored Oracle knowledge.

> **Onboarding more than one VM?** Skip the manual steps below and use the **fleet onboarder** —
> one command sets up SSH, deploys the repo, saves the SQLcl connection, and registers both MCP
> servers (namespaced per VM) for every VM in an inventory file. See [`fleet/README.md`](fleet/README.md):
> `python3 fleet/onboard.py --inventory fleet/inventory.json`. The manual single-VM steps below are
> still useful to understand what the onboarder automates.

## 1. Install the skill library

Drop the whole `oracle-dba-super/` tree into your Claude Code skills directory:

```bash
# project-local
cp -r oracle-dba-super .claude/skills/
# or user-global
cp -r oracle-dba-super ~/.claude/skills/
```

The master `SKILL.md` then routes any Oracle request to the right knowledge page or action domain.
(The vendored `knowledge/` also installs standalone via Oracle's installer: `npx skills add
oracle/skills/db` — but it is already bundled here.)

## 2. Prerequisites on the VM

- **SQLcl 25.2+** and **JRE 17 or 21** (the SQLcl MCP server prerequisites).
- **Claude Code** on the VM (or reachable to it).
- Database reachable; a **least-privilege** DB user for AI access (never SYS/SYSTEM).
  See `knowledge/security/privilege-management.md` and `knowledge/sqlcl/sqlcl-mcp-server.md`.

## 3. Bootstrap the VM (dry-run first)

```bash
# Linux — preview, then apply + register the MCP
bootstrap/bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp
bootstrap/bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp --execute
```
```powershell
# Windows
./bootstrap/bootstrap.ps1 -SqlclBin C:\sqlcl\bin\sql.exe -RegisterMcp
./bootstrap/bootstrap.ps1 -SqlclBin C:\sqlcl\bin\sql.exe -RegisterMcp -Execute
```

Bootstrap verifies SQLcl/JRE, checks for the saved connection, registers the `sqlcl` MCP, and
creates the log dir. It **never** takes a DB password — you save the connection yourself:

```bash
sql /nolog
SQL> conn -save dba_ai_conn -savepwd <DBA_AI_USER>/<pwd>@//<host>:1521/<service>
```

## 4. Two-MCP architecture

- **`sqlcl`** (official) — in-database SQL/PL-SQL via `run-sql`. Defaults to restrict level 4
  (no host commands); auto-logs to `DBTOOLS$MCP_LOG`, tags `V$SESSION` and queries.
- **`oracle-dba-ops`** (custom, **BUILT** at `mcp-server/`) — fronts RMAN/Data Pump/dgmgrl/srvctl/
  AHF/OS/recovery with tier guards + approval tokens, since SQLcl MCP cannot run host commands. It
  is a pure-stdlib Python gateway to the action scripts; register it with `bootstrap --register-mcp`
  (or `claude mcp add oracle-dba-ops python3 mcp-server/oracle_dba_ops_mcp.py`). Self-test:
  `python3 mcp-server/selftest.py` (12/12). One-step install + validate: `install.sh` / `install.ps1`.

Full details: `references/INTEGRATION-PLAYBOOK.md`; authoritative wiring:
`knowledge/sqlcl/sqlcl-mcp-server.md`.

## 5. Schedule T1/T2 jobs (optional)

```bash
# Linux: install a domain's cron (e.g. backup-and-recovery)
bootstrap/bootstrap.sh --cron backup-and-recovery --execute
# Windows: import the Task Scheduler XML
schtasks /Create /XML "backup-and-recovery\cron\task-scheduler.xml" /TN "oracle-dba-backup"
```

## 6. Validate before trusting (critical)

The skills are syntactically validated but **not yet run against a live database**. On a VM:

1. Run **T1 (read-only)** skills against a **non-prod clone** first (monitoring, status checks).
2. Run **T2** skills in **`--dry-run`** (the default) and review the previewed actions/logs.
3. Only `--execute` T2 after the dry-run looks right; keep **T3 runbook + approval-token** only.
4. Confirm AI sessions appear in `DBTOOLS$MCP_LOG` and `V$SESSION` (MODULE/ACTION) for audit.

## 7. Keep knowledge current

`knowledge/` is a point-in-time copy of `oracle/skills`. To refresh:

```bash
git -C oracle-skills-upstream pull
cp -r oracle-skills-upstream/db/. .claude/skills/oracle-dba-super/knowledge/
```

(Retain `NOTICE.md` and `knowledge/UPL-LICENSE.txt` per the UPL.)
