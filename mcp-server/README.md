# oracle-dba-ops — guarded host-operation MCP server

The companion to the official **SQLcl MCP** server. SQLcl handles in-database SQL/PL-SQL but
defaults to restrict level 4 and cannot run host commands; this server fills that gap for
RMAN / Data Pump / dgmgrl / srvctl / AHF / recovery / OS work — **as a typed, tier-aware gateway
to the vetted action scripts in this library** (it does not re-implement those binaries).

- Zero dependencies: pure Python 3 stdlib, JSON-RPC 2.0 over stdio.
- Reads each action's risk tier from its own `# TIER:` banner (single source of truth).
- **T1** runs read-only · **T2** runs `--dry-run` by default (`execute=true` to act) · **T3** is
  refused and points to the runbook (runbook-only by policy, even with a token).
- Hardening: `shell=False`, shell-metacharacter rejection, path-traversal containment under the
  skill root. Credentials are never handled here (in-DB auth stays in the SQLcl wallet).

## Tools

| Tool | Tier | Purpose |
|------|------|---------|
| `list_domains` | T1 | list the 24 action domains on this host |
| `list_actions` | T1 | list a domain's runnable scripts, each with its tier |
| `describe_action` | T1 | show a script's header/usage + tier (no run) |
| `read_runbook` | T1 | return a domain's Tier-3 runbook for planning |
| `run_action` | tiered | run a domain action under the autonomy policy |

**Named convenience tools** (thin, discoverable wrappers over `run_action` — same tier guards):
`rman_backup` (full/incremental/archivelog), `backup_status`, `dataguard_status`, `db_health`,
`tablespace_usage`, `alert_log_scan`, `blocking_locks`, `perf_triage`, `audit_report`,
`datapump_export`, `crosscheck_delete`, `gather_stats`, `recompile_invalid`.

## Register with Claude Code

```bash
# Linux/macOS
claude mcp add oracle-dba-ops python3 /path/to/oracle-dba-super/mcp-server/oracle_dba_ops_mcp.py
```
```powershell
# Windows
claude mcp add oracle-dba-ops python C:\path\to\oracle-dba-super\mcp-server\oracle_dba_ops_mcp.py
```
Or in `.mcp.json`:
```json
{ "mcpServers": {
    "sqlcl":          { "command": "/opt/sqlcl/bin/sql", "args": ["-mcp"] },
    "oracle-dba-ops": { "command": "python3", "args": ["/path/to/oracle-dba-super/mcp-server/oracle_dba_ops_mcp.py"] }
} }
```
The server auto-detects the skill root as its parent directory. Override with `ODB_SKILL_ROOT`.

## Self-test (no database required)

```bash
python3 mcp-server/selftest.py
```
Drives the server in NOEXEC mode and asserts the protocol, tier parsing, dry-run/execute decision,
T3 refusal (±token), and metacharacter/traversal rejection. **Status: 12/12 pass.**

## Environment

`ODB_SKILL_ROOT`, `ODB_APPROVAL_TOKEN`, `ODB_APPROVAL_PATTERN`, `ODB_LOG_ROOT`, `ODB_OPS_TIMEOUT`,
`ODB_OPS_NOEXEC` (self-test only). See the module docstring in `oracle_dba_ops_mcp.py`.
