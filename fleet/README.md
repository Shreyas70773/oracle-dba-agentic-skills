# Fleet onboarding

Onboard the library onto **many Oracle VMs** with one command. You edit a small inventory file, run
`onboard.py`, type each VM's credentials once when prompted, and every VM ends up with **both MCP
servers registered** in your Claude Code config — addressable side by side. A VM-side
auto-provisioner (`provision_vm.sh`) does the messy parts (Java 17, env, listener/connection) for you.

## The model

Claude Code runs on your **control host**; each Oracle VM runs the work. The MCP servers launch
**on each VM over SSH**, so they automatically use the `.sh` scripts — **the `.ps1` files are simply
unused on Linux** (they exist for Windows-host deployments). Tools are **namespaced per VM**
(`oracle-dba-ops-linux8`, `sqlcl-linux8`, `oracle-dba-ops-ggsrv1`, …) so multiple VMs coexist.

## Usage

```bash
cp fleet/inventory.example.json fleet/inventory.json   # edit for your VMs (no passwords in here)
python3 fleet/onboard.py --inventory fleet/inventory.json --dry-run    # preview (no SSH/writes)
python3 fleet/onboard.py --inventory fleet/inventory.json              # onboard them all
python3 fleet/onboard.py --inventory fleet/inventory.json --install-java   # also install Java 17 if missing
```
Flags: `--only <vm>`, `--skip-sqlcl`, `--install-java`, `--dry-run`.
Afterwards: relaunch Claude Code and run `claude mcp list`.

## What it does per VM (auto-checks + auto-install)

1. **SSH** — generate a fleet key if needed; install it (`ssh-copy-id`, SSH password once).
2. **Deploy** — `scp` the repo to `remote_repo_dir`.
3. **Provision** (`provision_vm.sh`, run in a **login shell** so the Oracle env is present):
   - **Detects** `ORACLE_HOME`, the SQLcl binary, and the SQLcl version (needs ≥ 25.2).
   - **Java 17** — `sql -mcp` requires **Java 17+**, but the DB-bundled JDK is usually Java 11. It
     searches `/usr/lib/jvm` + `$ORACLE_HOME/jdk`; with `--install-java` it installs
     `java-17-openjdk-headless` (passwordless sudo, or a sudo password you supply). If it can't get
     root, it prints the one command to run as root and continues (the ops MCP still works).
   - **Wrapper** — writes `~/.oracle-dba-skills/sqlcl-mcp.sh` that exports the right
     `JAVA_HOME`/`ORACLE_HOME`/`PATH` and runs `sql -mcp` (so it works under a bare SSH launch).
   - **Connection** — saves the `dba_ai_conn` wallet connection, trying in order: **OS-auth
     `/ as sysdba`** (no listener needed — the robust local path), your explicit `db_connect`, then
     **auto-discovered** strings from `lsnrctl status` (it runs `ALTER SYSTEM REGISTER` first if the
     listener "supports no services", and verifies each candidate with a real query).
   - Runs the `oracle-dba-ops` self-test.
4. **Register MCP** — merges `oracle-dba-ops-<vm>` (always; launched via `bash -lc` so `rman`/`sql`
   are on PATH for the action scripts) and `sqlcl-<vm>` (if SQLcl is ready — points at the wrapper)
   into your `.mcp.json`, written directly (more reliable than `claude mcp add`).

## Inventory

See `inventory.example.json`.
- `control.ssh_key`, `control.mcp_config` (default `~/.mcp.json`).
- `vms[].name / ssh_host / ssh_port / ssh_user / remote_repo_dir`.
- `vms[].sqlcl`:
  - `enabled` (default true), `conn_name` (default `dba_ai_conn`).
  - **Easiest (dev):** `"db_user":"sys","sysdba":true` → OS-auth `/ as sysdba`, **no listener/port/
    service required**, no password prompt.
  - **Least-privilege (recommended for prod):** `"db_user":"DBA_AI","sysdba":false` and optionally
    `"db_connect":"//host:port/service"`; you'll be prompted for the password (streamed over SSH
    stdin into `conn -save -savepwd`, never stored or placed in argv).
- **No passwords live in the inventory.**

## Troubleshooting (every snag we hit, and the fix)

| Symptom | Fix (now automated, or do this) |
|---|---|
| `SQLcl -mcp requires Java 17` (bundled JDK is 11) | provisioner finds/installs Java 17 + writes a wrapper that sets `JAVA_HOME`; use `--install-java` (or install `java-17-openjdk-headless` as root once) |
| `sql`/`rman` "not found" over SSH | non-login SSH lacks the Oracle env → provisioner uses a login shell + a self-contained wrapper; the ops MCP launches via `bash -lc` |
| `ORA-12541 no listener` on `127.0.0.1:1521` | listener is often on **1522** and bound to the **NAT IP** (10.0.2.15), not loopback → provisioner discovers host/port from `lsnrctl`, or use OS-auth `/ as sysdba` |
| `ORA-12514 service not registered` | run `ALTER SYSTEM REGISTER` (provisioner does this) and use the real service incl. `.localdomain` suffix (provisioner discovers + verifies it) |
| listener "supports no services" | provisioner issues `ALTER SYSTEM REGISTER` then re-checks |
| pasting into SQLcl shows `200~` / `prompt:` garbage | terminal bracketed-paste mode — run `printf '\e[?2004l'` first. (The onboarder never pastes into interactive SQLcl, so it avoids this entirely.) |
| Windows `git clone` SSL error | `git config --global http.sslBackend schannel` |
| `claude mcp add` opens a chat / rejects `-s`/`--scope` | don't use it — `onboard.py` writes `.mcp.json` directly with the `{ "mcpServers": { … } }` wrapper |
| MCP not picked up | `.mcp.json` must be at your `claude` launch dir or `~/.mcp.json`; approve project servers or set `"enableAllProjectMcpServers": true` |
| VirtualBox NAT, host can't reach VM | forward a host port to guest 22 (`VBoxManage modifyvm <vm> --natpf1 "ssh,tcp,,2222,,22"`) and use `127.0.0.1:2222` |

## Security

Passwords are entered interactively (`getpass`) and streamed over the encrypted SSH connection on
stdin — never written to the inventory/disk and never on a command line. The fleet SSH key has no
passphrase (for non-interactive MCP launches) — protect the control host, or supply your own key.
Prefer a **least-privilege** DB user in production (see `../knowledge/security/privilege-management.md`);
SYSDBA OS-auth is offered for convenience on dev VMs.
