# bootstrap/ — VM setup for oracle-dba-super

Cross-platform setup so this library runs natively on a database VM (or any host with the DB
reachable) through Claude Code.

- `bootstrap.sh` — Linux/Unix
- `bootstrap.ps1` — Windows (behaviour-equivalent)

## What it does (T2, `--dry-run` by default)

1. Verify **SQLcl ≥ 25.2** and a **JRE 17/21** (SQLcl MCP prerequisites).
2. Confirm the least-privilege saved connection (`dba_ai_conn`) exists — or print the exact
   `conn -save -savepwd` command for you to run (it **never** takes a DB password as an argument).
3. Register the official **SQLcl MCP** server with Claude Code (`claude mcp add`, idempotent).
4. Create the canonical log directory.
5. Optionally install a domain's cron / print the Task Scheduler import command.

## Usage

```bash
# Linux: preview, then apply + register MCP
./bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp            # dry-run preview
./bootstrap.sh --sqlcl-bin /opt/sqlcl/bin/sql --register-mcp --execute  # apply
./bootstrap.sh --cron backup-and-recovery --execute                    # install T1/T2 cron
```
```powershell
# Windows
./bootstrap.ps1 -SqlclBin C:\sqlcl\bin\sql.exe -RegisterMcp            # dry-run preview
./bootstrap.ps1 -SqlclBin C:\sqlcl\bin\sql.exe -RegisterMcp -Execute   # apply
```

## Safety

Dry-run is the default; pass `--execute` / `-Execute` to act. No credentials are ever passed on
the command line — they live in the SQLcl wallet (`~/.dbtools`, saved with `-savepwd`). See
`../INSTALL.md`, `../references/INTEGRATION-PLAYBOOK.md`, and `../knowledge/sqlcl/sqlcl-mcp-server.md`.
