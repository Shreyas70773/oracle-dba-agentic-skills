#!/usr/bin/env python3
"""
fleet/onboard.py — one-command onboarding for the oracle-dba-agentic-skills library across many
Oracle VMs. Run this ONCE on your control host (the machine running Claude Code); it sets up every
VM listed in an inventory file and registers their MCP servers with Claude Code.

Per VM, it:
  1. ensures an SSH key and installs it on the VM (ssh-copy-id — you type the SSH password once),
  2. deploys the repo to the VM (scp) and runs the MCP self-test there,
  3. sets up SQLcl: verifies SQLcl >= 25.2 and saves the wallet connection `dba_ai_conn`
     (you type the DB password once; it is sent over the encrypted SSH stdin to `conn -save
     -savepwd` — never written to disk on the control host and never placed in a command line),
  4. registers BOTH MCP servers for that VM, namespaced (`oracle-dba-ops-<vm>`, `sqlcl-<vm>`),
     by writing directly to your Claude Code `.mcp.json` (robust across CLI versions).

Everything is idempotent — re-running updates in place. Use --dry-run to preview without touching
anything (no SSH, no writes). The .ps1 scripts in the repo are inert on Linux VMs; the MCP server
auto-selects the .sh variants there.

Usage:
    python3 fleet/onboard.py --inventory fleet/inventory.json
    python3 fleet/onboard.py --inventory fleet/inventory.json --dry-run
    python3 fleet/onboard.py --inventory fleet/inventory.json --only linux8
    python3 fleet/onboard.py --inventory fleet/inventory.json --skip-sqlcl

Inventory format: see fleet/inventory.example.json. DB/SSH passwords are NEVER stored there.
"""
import argparse
import getpass
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent          # .../oracle-dba-agentic-skills
OPS_REL = "mcp-server/oracle_dba_ops_mcp.py"


def log(msg):
    print(msg, flush=True)


def expand(p):
    return str(Path(os.path.expanduser(p)).resolve()) if p else p


def have(cmd):
    return shutil.which(cmd) is not None


# ----------------------------- SSH helpers -----------------------------
def ssh_target(vm):
    return f'{vm["ssh_user"]}@{vm["ssh_host"]}'


def ssh_base_args(vm, key, batch=True):
    a = ["-i", key, "-p", str(vm.get("ssh_port", 22)),
         "-o", "StrictHostKeyChecking=accept-new"]
    if batch:
        a += ["-o", "BatchMode=yes"]
    return a


def ssh_run(vm, key, remote_cmd, capture=True, stdin_text=None, batch=True, timeout=120):
    """Run a remote command over SSH (key auth)."""
    cmd = ["ssh"] + ssh_base_args(vm, key, batch) + [ssh_target(vm), remote_cmd]
    return subprocess.run(cmd, input=stdin_text, capture_output=capture, text=True, timeout=timeout)


def key_auth_works(vm, key):
    try:
        r = ssh_run(vm, key, "echo ok", timeout=15)
        return r.returncode == 0 and "ok" in (r.stdout or "")
    except Exception:
        return False


def install_key(vm, key):
    """Interactive: install the public key on the VM (prompts for the SSH password once)."""
    pub = key + ".pub"
    if have("ssh-copy-id"):
        cmd = ["ssh-copy-id", "-i", pub, "-p", str(vm.get("ssh_port", 22)),
               "-o", "StrictHostKeyChecking=accept-new", ssh_target(vm)]
        log(f"  installing SSH key (enter the VM's SSH password for {ssh_target(vm)} once)…")
        return subprocess.run(cmd).returncode == 0
    # Fallback: pipe the pubkey over an interactive ssh (password prompt passes through).
    pubtext = Path(pub).read_text()
    cmd = ["ssh"] + ssh_base_args(vm, key, batch=False) + [
        ssh_target(vm), "umask 077; mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"]
    log(f"  installing SSH key via stdin (enter the SSH password for {ssh_target(vm)} once)…")
    return subprocess.run(cmd, input=pubtext, text=True).returncode == 0


def ensure_key(key):
    pub = key + ".pub"
    if Path(key).exists() and Path(pub).exists():
        return
    Path(key).parent.mkdir(parents=True, exist_ok=True)
    log(f"  generating SSH key {key}…")
    subprocess.run(["ssh-keygen", "-t", "ed25519", "-f", key, "-N", "", "-C",
                    "oracle-dba-agentic-skills-fleet"], check=True)


# ----------------------------- steps -----------------------------
def deploy_repo(vm, key):
    remote = vm.get("remote_repo_dir", f'/home/{vm["ssh_user"]}/oracle-dba-agentic-skills')
    parent = os.path.dirname(remote.rstrip("/"))
    ssh_run(vm, key, f"mkdir -p {parent}", timeout=30)
    log(f"  deploying repo -> {ssh_target(vm)}:{remote} (scp)…")
    # scp uses -P (uppercase) for the port:
    scp = ["scp", "-i", key, "-P", str(vm.get("ssh_port", 22)),
           "-o", "StrictHostKeyChecking=accept-new", "-o", "BatchMode=yes",
           "-r", str(REPO_ROOT), f"{ssh_target(vm)}:{parent}/"]
    r = subprocess.run(scp, capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        log(f"  WARN: scp failed: {r.stderr.strip()[:300]}")
        return None
    # the scp lands as <parent>/<repo_root_basename>; normalize to remote_repo_dir
    landed = f"{parent}/{REPO_ROOT.name}"
    if landed.rstrip("/") != remote.rstrip("/"):
        ssh_run(vm, key, f"rm -rf {remote} && mv {landed} {remote}", timeout=30)
    return remote


def run_selftest(vm, key, remote):
    log("  running MCP self-test on the VM…")
    r = ssh_run(vm, key, f"python3 {remote}/{'mcp-server/selftest.py'}", timeout=120)
    tail = (r.stdout or "").strip().splitlines()[-1:] or [""]
    log(f"    -> {tail[0]}")
    return r.returncode == 0


def setup_sqlcl(vm, key, remote):
    """Verify SQLcl >=25.2 on the VM and save the dba_ai_conn wallet connection. Returns True if
    the sqlcl MCP should be registered for this VM."""
    sq = vm.get("sqlcl", {})
    if not sq.get("enabled", True):
        return False
    r = ssh_run(vm, key, "sql -V 2>/dev/null || echo MISSING", timeout=30)
    out = (r.stdout or "") + (r.stderr or "")
    if "MISSING" in out or not out.strip():
        log("  SQLcl not found on the VM — skipping sqlcl MCP for this VM.")
        log("    Install SQLcl 25.2+ and a JRE 17/21, then re-run onboarding. See knowledge/sqlcl/sqlcl-mcp-server.md")
        return False
    import re
    m = re.search(r"(\d+)\.(\d+)", out)
    if not m or (int(m.group(1)), int(m.group(2))) < (25, 2):
        log(f"  SQLcl version {m.group(0) if m else '?'} < 25.2 — sqlcl MCP needs 25.2+. Skipping sqlcl for this VM.")
        return False
    conn_name = sq.get("conn_name", "dba_ai_conn")
    db_user = sq.get("db_user", "DBA_AI")
    db_connect = sq.get("db_connect", "//localhost:1521/FREEPDB1")
    # check if the connection already exists (idempotent)
    chk = ssh_run(vm, key, "sql -nolog 2>/dev/null <<'EOF'\nshow connections\nexit\nEOF", timeout=30)
    if conn_name in (chk.stdout or ""):
        log(f"  SQLcl connection '{conn_name}' already saved on the VM (ok).")
        return True
    pwd = getpass.getpass(f"  DB password for {db_user}@{db_connect} on {vm['name']} (saved to wallet, not stored here): ")
    # send the conn -save over SSH stdin; password never appears in argv/process list.
    save_script = f"conn -save {conn_name} -savepwd {db_user}/{pwd}@{db_connect}\nexit\n"
    rr = ssh_run(vm, key, "sql /nolog", stdin_text=save_script, timeout=60)
    ok = "Saved" in (rr.stdout or "") or rr.returncode == 0
    log(f"  SQLcl connection '{conn_name}' saved on the VM." if ok else f"  WARN: saving '{conn_name}' may have failed: {(rr.stderr or rr.stdout or '')[:200]}")
    return ok


def mcp_entries(vm, key, remote, with_sqlcl):
    """Build the .mcp.json server entries for this VM (namespaced)."""
    base = ssh_base_args(vm, key) + [ssh_target(vm)]
    entries = {
        f"oracle-dba-ops-{vm['name']}": {
            "command": "ssh",
            "args": base + ["python3", f"{remote}/{OPS_REL}"],
        }
    }
    if with_sqlcl:
        entries[f"sqlcl-{vm['name']}"] = {"command": "ssh", "args": base + ["sql", "-mcp"]}
    return entries


def merge_mcp_config(path, all_entries, dry_run):
    p = Path(os.path.expanduser(path))
    data = {}
    if p.exists():
        try:
            data = json.loads(p.read_text() or "{}")
        except Exception:
            log(f"  WARN: {p} is not valid JSON; it will be replaced.")
            data = {}
    servers = data.get("mcpServers", {})
    servers.update(all_entries)
    data["mcpServers"] = servers
    rendered = json.dumps(data, indent=2)
    if dry_run:
        log(f"\n[dry-run] would write {p} with these servers:\n{rendered}")
        return
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(rendered)
    log(f"  wrote MCP config -> {p}  (servers: {', '.join(all_entries)})")


# ----------------------------- main -----------------------------
def main():
    ap = argparse.ArgumentParser(description="Fleet onboarding for oracle-dba-agentic-skills.")
    ap.add_argument("--inventory", required=True, help="path to inventory JSON")
    ap.add_argument("--dry-run", action="store_true", help="preview only; no SSH, no writes")
    ap.add_argument("--only", help="onboard only this VM name")
    ap.add_argument("--skip-sqlcl", action="store_true", help="skip SQLcl setup / sqlcl MCP")
    args = ap.parse_args()

    inv = json.loads(Path(args.inventory).read_text())
    ctrl = inv.get("control", {})
    key = expand(ctrl.get("ssh_key", "~/.ssh/oracle_fleet_key")) if not args.dry_run else os.path.expanduser(ctrl.get("ssh_key", "~/.ssh/oracle_fleet_key"))
    mcp_config = ctrl.get("mcp_config", "~/.mcp.json")
    vms = [v for v in inv.get("vms", []) if not args.only or v["name"] == args.only]
    if not vms:
        log("No VMs to onboard (check --only / inventory)."); sys.exit(2)

    log(f"== Fleet onboarding: {len(vms)} VM(s) | key={key} | mcp_config={mcp_config} | dry_run={args.dry_run} ==")
    if not args.dry_run:
        for tool in ("ssh", "scp", "ssh-keygen"):
            if not have(tool):
                log(f"ERROR: '{tool}' not found on PATH (need OpenSSH client)."); sys.exit(3)
        ensure_key(key)

    all_entries = {}
    summary = []
    for vm in vms:
        name = vm["name"]
        remote = vm.get("remote_repo_dir", f'/home/{vm["ssh_user"]}/oracle-dba-agentic-skills')
        log(f"\n--- {name}  ({ssh_target(vm)}:{vm.get('ssh_port', 22)}) ---")
        if args.dry_run:
            with_sqlcl = not args.skip_sqlcl and vm.get("sqlcl", {}).get("enabled", True)
            all_entries.update(mcp_entries(vm, key, remote, with_sqlcl))
            summary.append((name, "planned"))
            continue
        # 1. SSH access
        if not key_auth_works(vm, key):
            if not install_key(vm, key) or not key_auth_works(vm, key):
                log(f"  ERROR: could not establish key-based SSH to {name}; skipping."); summary.append((name, "ssh-failed")); continue
        log("  SSH key auth: OK")
        # 2. deploy + selftest
        remote = deploy_repo(vm, key) or remote
        st = run_selftest(vm, key, remote)
        # 3. SQLcl
        with_sqlcl = (not args.skip_sqlcl) and setup_sqlcl(vm, key, remote)
        # 4. collect MCP entries
        all_entries.update(mcp_entries(vm, key, remote, with_sqlcl))
        summary.append((name, f"ok (selftest={'pass' if st else 'check'}, sqlcl={'on' if with_sqlcl else 'off'})"))

    # 5. register all MCP servers in one write
    if all_entries:
        merge_mcp_config(mcp_config, all_entries, args.dry_run)

    log("\n== Summary ==")
    for n, s in summary:
        log(f"  {n}: {s}")
    if not args.dry_run:
        log("\nDone. Restart Claude Code (or it will pick up .mcp.json on next launch). Verify with: claude mcp list")
        log("Each VM is addressable via its namespaced tools, e.g. oracle-dba-ops-" + (vms[0]['name'] if vms else '<vm>') + " and sqlcl-" + (vms[0]['name'] if vms else '<vm>') + ".")


if __name__ == "__main__":
    main()
