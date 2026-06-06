# Fleet onboarding

Onboard the library onto **many Oracle VMs** with one command, instead of hand-wiring each one.
You edit a small inventory file, run `onboard.py`, type each VM's credentials once when prompted,
and every VM ends up with **both MCP servers registered** in your Claude Code config — addressable
side by side.

## The model

Claude Code runs on your **control host** (laptop/jump box). Each Oracle VM runs the actual work.
The MCP servers are launched **on each VM over SSH**:

```
Claude Code (control host)
   ├── ssh → linux8  → python3 …/oracle_dba_ops_mcp.py   (host ops: RMAN, dgmgrl, srvctl, …)
   │                  → sql -mcp                           (in-DB SQL/PL-SQL via dba_ai_conn)
   └── ssh → ggsrv1  → python3 …/oracle_dba_ops_mcp.py
                      → sql -mcp
```

Because the MCP servers execute **on the Linux VM**, they automatically use the `.sh` scripts —
**the `.ps1` files are simply unused on Linux** (they exist for Windows-host deployments). So the
"it's Linux but the repo has `.ps1`" concern is a non-issue for the running system.

Each VM's tools are **namespaced** so multiple VMs coexist:
`oracle-dba-ops-linux8`, `sqlcl-linux8`, `oracle-dba-ops-ggsrv1`, …

## Prerequisites

- **Control host:** OpenSSH client (`ssh`, `scp`, `ssh-keygen`, ideally `ssh-copy-id`), Python 3, Claude Code.
- **Each VM:** SSH reachable (direct, or VirtualBox NAT port-forward host→22), Python 3, and — for
  the `sqlcl` MCP — **SQLcl 25.2+** with a **JRE 17/21**, plus a least-privilege DB user.
- VirtualBox NAT note: forward a host port to the guest's 22, e.g.
  `VBoxManage modifyvm <vm> --natpf1 "ssh,tcp,,2222,,22"`, then use `ssh_host:127.0.0.1`, `ssh_port:2222`.

## Usage

```bash
cp fleet/inventory.example.json fleet/inventory.json   # edit for your VMs
python3 fleet/onboard.py --inventory fleet/inventory.json --dry-run   # preview (no SSH, no writes)
python3 fleet/onboard.py --inventory fleet/inventory.json             # do it
```

Flags: `--only <vm>` (one VM), `--skip-sqlcl` (host-ops MCP only), `--dry-run` (preview).

You'll be prompted **once per VM** for the SSH password (to install the key) and the DB password
(to save the wallet connection). Neither is stored on disk or placed on a command line — the DB
password is streamed over the encrypted SSH connection straight into SQLcl's `conn -save -savepwd`.

After it finishes, restart Claude Code (or relaunch) and verify: `claude mcp list`.

## What it does per VM (all idempotent)

1. **SSH key** — generate a shared fleet key if needed; install it on the VM (`ssh-copy-id`).
2. **Deploy** — `scp` the repo to `remote_repo_dir`; run `mcp-server/selftest.py` (expect 15/15).
3. **SQLcl** — verify `sql -V >= 25.2`; if present, save the `dba_ai_conn` wallet connection. If
   absent, it skips the `sqlcl` MCP for that VM and tells you what to install (it does **not** fail
   the rest of onboarding — `oracle-dba-ops` still works).
4. **Register MCP** — merge `oracle-dba-ops-<vm>` (+ `sqlcl-<vm>` if SQLcl is ready) into your
   `.mcp.json`, writing the file directly (more reliable than `claude mcp add`).

## Inventory

See `inventory.example.json`. Keys:
- `control.ssh_key` — path to the fleet SSH key (created if missing).
- `control.mcp_config` — where to write MCP servers (default `~/.mcp.json`; this is the location
  Claude Code picks up when you launch it from your home directory — see Troubleshooting).
- `vms[].name / ssh_host / ssh_port / ssh_user / remote_repo_dir`.
- `vms[].sqlcl` — `{ enabled, conn_name, db_user, db_connect }`. **No passwords in this file.**

## Troubleshooting (lessons baked in)

| Symptom | Fix |
|---|---|
| `git clone` fails: *SSL certificate problem* on Windows | `git config --global http.sslBackend schannel` (uses the Windows cert store) |
| `claude mcp add …` opens an interactive chat / rejects `-s`/`--scope` | Don't use it for this — `onboard.py` writes `.mcp.json` directly |
| MCP server shows nothing / not picked up | `.mcp.json` must be at the directory you launch `claude` from (project root) **or** `~/.mcp.json`, and must use the `{ "mcpServers": { … } }` wrapper. `onboard.py` handles the wrapper. |
| `claude mcp list` shows ⏸ *Pending* for project `.mcp.json` | approve it, or set `"enableAllProjectMcpServers": true` in settings.json |
| Hostname won't resolve / can't reach VM | for VirtualBox NAT use `127.0.0.1` + the forwarded host port, not the guest's `10.0.2.15` |
| `sqlcl` MCP not registered | install SQLcl 25.2+ and a JRE 17/21 on the VM, then re-run onboarding (see `knowledge/sqlcl/sqlcl-mcp-server.md`) |

## Security

- Passwords are entered interactively (`getpass`) and never written to the inventory, disk, or argv.
- The fleet SSH key is created with no passphrase for non-interactive MCP launches; protect the
  control host accordingly, or supply your own key path and management.
- The DB user should be **least-privilege** (never SYS/SYSTEM); the connection is wallet-backed
  (`-savepwd` into `~/.dbtools` on the VM). See `../knowledge/security/privilege-management.md`.
