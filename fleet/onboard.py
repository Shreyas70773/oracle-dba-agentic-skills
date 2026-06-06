#!/usr/bin/env python3
"""
fleet/onboard.py — one-command onboarding for the oracle-dba-agentic-skills library across many
Oracle VMs. Run ONCE on your control host (where Claude Code runs). For each VM in the inventory it:

  1. ensures an SSH key and installs it on the VM (ssh-copy-id — you type the SSH password once),
  2. deploys the repo (scp),
  3. runs `fleet/provision_vm.sh` on the VM IN A LOGIN SHELL, which auto-detects the Oracle env and
     fixes the real-world gotchas: finds/auto-installs Java 17 (needed by `sql -mcp`), writes a
     self-contained SQLcl MCP wrapper, ALTER SYSTEM REGISTERs + discovers the listener service, and
     saves the `dba_ai_conn` wallet connection (trying OS-auth `/ as sysdba` and discovered connect
     strings, verifying each). DB/sudo passwords are streamed over SSH stdin — never in argv.
  4. registers BOTH MCP servers for that VM, namespaced (`oracle-dba-ops-<vm>`, `sqlcl-<vm>`),
     written directly to `.mcp.json`. The ops server launches via `bash -lc` so its action scripts
     inherit ORACLE_HOME/PATH; the sqlcl server points at the provisioned wrapper.

Idempotent; `--dry-run` previews without SSH/writes. On Linux VMs the repo's `.ps1` files are unused
(the MCP server auto-selects `.sh`); not a mismatch.

Usage:
    python3 fleet/onboard.py --inventory fleet/inventory.json
    python3 fleet/onboard.py --inventory fleet/inventory.json --dry-run
    python3 fleet/onboard.py --inventory fleet/inventory.json --only linux8 --install-java
"""
import argparse
import getpass
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
OPS_REL = "mcp-server/oracle_dba_ops_mcp.py"
PROVISION_REL = "fleet/provision_vm.sh"


def log(msg=""):
    print(msg, flush=True)


def have(cmd):
    return shutil.which(cmd) is not None


def ssh_target(vm):
    return f'{vm["ssh_user"]}@{vm["ssh_host"]}'


def ssh_base_args(vm, key, batch=True):
    a = ["-i", key, "-p", str(vm.get("ssh_port", 22)), "-o", "StrictHostKeyChecking=accept-new"]
    if batch:
        a += ["-o", "BatchMode=yes"]
    return a


def ssh_run(vm, key, remote_cmd, stdin_text=None, timeout=120):
    cmd = ["ssh"] + ssh_base_args(vm, key) + [ssh_target(vm), remote_cmd]
    return subprocess.run(cmd, input=stdin_text, capture_output=True, text=True, timeout=timeout)


def key_auth_works(vm, key):
    try:
        r = ssh_run(vm, key, "echo ok", timeout=15)
        return r.returncode == 0 and "ok" in (r.stdout or "")
    except Exception:
        return False


def ensure_key(key):
    if Path(key).exists() and Path(key + ".pub").exists():
        return
    Path(key).parent.mkdir(parents=True, exist_ok=True)
    log(f"  generating SSH key {key}…")
    subprocess.run(["ssh-keygen", "-t", "ed25519", "-f", key, "-N", "", "-C",
                    "oracle-dba-agentic-skills-fleet"], check=True)


def install_key(vm, key):
    pub = key + ".pub"
    if have("ssh-copy-id"):
        log(f"  installing SSH key (enter the SSH password for {ssh_target(vm)} once)…")
        return subprocess.run(["ssh-copy-id", "-i", pub, "-p", str(vm.get("ssh_port", 22)),
                               "-o", "StrictHostKeyChecking=accept-new", ssh_target(vm)]).returncode == 0
    pubtext = Path(pub).read_text()
    cmd = ["ssh"] + ssh_base_args(vm, key, batch=False) + [
        ssh_target(vm), "umask 077; mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"]
    log(f"  installing SSH key via stdin (enter the SSH password for {ssh_target(vm)} once)…")
    return subprocess.run(cmd, input=pubtext, text=True).returncode == 0


def deploy_repo(vm, key):
    remote = vm.get("remote_repo_dir", f'/home/{vm["ssh_user"]}/oracle-dba-agentic-skills')
    parent = os.path.dirname(remote.rstrip("/"))
    ssh_run(vm, key, f"mkdir -p {parent}", timeout=30)
    log(f"  deploying repo -> {ssh_target(vm)}:{remote} (scp)…")
    scp = ["scp", "-i", key, "-P", str(vm.get("ssh_port", 22)),
           "-o", "StrictHostKeyChecking=accept-new", "-o", "BatchMode=yes",
           "-r", str(REPO_ROOT), f"{ssh_target(vm)}:{parent}/"]
    r = subprocess.run(scp, capture_output=True, text=True, timeout=900)
    if r.returncode != 0:
        log(f"  WARN: scp failed: {(r.stderr or '').strip()[:300]}")
        return None
    landed = f"{parent}/{REPO_ROOT.name}"
    if landed.rstrip("/") != remote.rstrip("/"):
        ssh_run(vm, key, f"rm -rf {remote} && mv {landed} {remote}", timeout=30)
    ssh_run(vm, key, f"chmod +x {remote}/{PROVISION_REL} 2>/dev/null || true", timeout=20)
    return remote


def env_block(vm, remote, args, db_pwd, sudo_pwd):
    sq = vm.get("sqlcl", {})
    enabled = sq.get("enabled", True) and not args.skip_sqlcl
    lines = [
        f"ODB_REMOTE_DIR={remote}",
        f"ODB_CONN_NAME={sq.get('conn_name', 'dba_ai_conn')}",
        f"ODB_SKIP_SQLCL={'no' if enabled else 'yes'}",
        f"ODB_DB_USER={sq.get('db_user', '')}",
        f"ODB_DB_CONNECT={sq.get('db_connect', '')}",
        f"ODB_DB_SYSDBA={'yes' if sq.get('sysdba', False) else 'no'}",
        f"ODB_INSTALL_JAVA={'yes' if args.install_java else 'no'}",
        f"ODB_DB_PASSWORD={db_pwd}",
        f"ODB_SUDO_PASSWORD={sudo_pwd}",
        "__ODB_ENV_END__", "",
    ]
    return "\n".join(lines)


def run_provision(vm, key, remote, block):
    log("  provisioning on the VM (env detect, Java 17, wrapper, connection, self-test)…")
    remote_cmd = f"bash -lc 'bash {remote}/{PROVISION_REL}'"
    cmd = ["ssh"] + ssh_base_args(vm, key) + [ssh_target(vm), remote_cmd]
    r = subprocess.run(cmd, input=block, capture_output=True, text=True, timeout=900)
    for line in (r.stderr or "").strip().splitlines():
        log("    " + line)
    for line in reversed((r.stdout or "").strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                return json.loads(line)
            except Exception:
                continue
    log("  WARN: no JSON summary from provisioner.")
    return {}


def mcp_entries(vm, key, remote, summary):
    base = ssh_base_args(vm, key) + [ssh_target(vm)]
    entries = {
        f"oracle-dba-ops-{vm['name']}": {
            "command": "ssh",
            "args": base + ["bash", "-lc", f"python3 {remote}/{OPS_REL}"],
        }
    }
    if summary.get("sqlcl_ready") and summary.get("wrapper"):
        entries[f"sqlcl-{vm['name']}"] = {"command": "ssh", "args": base + [summary["wrapper"]]}
    return entries


def merge_mcp_config(path, all_entries, dry_run):
    p = Path(os.path.expanduser(path))
    data = {}
    if p.exists():
        try:
            data = json.loads(p.read_text() or "{}")
        except Exception:
            log(f"  WARN: {p} is not valid JSON; replacing.")
    servers = data.get("mcpServers", {})
    servers.update(all_entries)
    data["mcpServers"] = servers
    rendered = json.dumps(data, indent=2)
    if dry_run:
        log(f"\n[dry-run] would write {p} with servers: {', '.join(all_entries)}\n{rendered}")
        return
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(rendered)
    log(f"  wrote MCP config -> {p}  (servers: {', '.join(all_entries)})")


def main():
    ap = argparse.ArgumentParser(description="Fleet onboarding for oracle-dba-agentic-skills.")
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--dry-run", action="store_true", help="preview only; no SSH, no writes")
    ap.add_argument("--only", help="onboard only this VM name")
    ap.add_argument("--skip-sqlcl", action="store_true", help="skip SQLcl setup / sqlcl MCP")
    ap.add_argument("--install-java", action="store_true",
                    help="attempt to install Java 17 on the VM if missing (may prompt for sudo password)")
    args = ap.parse_args()

    inv = json.loads(Path(args.inventory).read_text())
    ctrl = inv.get("control", {})
    key = os.path.expanduser(ctrl.get("ssh_key", "~/.ssh/oracle_fleet_key"))
    mcp_config = ctrl.get("mcp_config", "~/.mcp.json")
    vms = [v for v in inv.get("vms", []) if not args.only or v["name"] == args.only]
    if not vms:
        log("No VMs to onboard."); sys.exit(2)

    log(f"== Fleet onboarding: {len(vms)} VM(s) | key={key} | mcp_config={mcp_config} | dry_run={args.dry_run} ==")
    if not args.dry_run:
        for tool in ("ssh", "scp", "ssh-keygen"):
            if not have(tool):
                log(f"ERROR: '{tool}' not on PATH (need OpenSSH client)."); sys.exit(3)
        ensure_key(key)

    all_entries, summary_rows = {}, []
    for vm in vms:
        name = vm["name"]
        remote = vm.get("remote_repo_dir", f'/home/{vm["ssh_user"]}/oracle-dba-agentic-skills')
        sq = vm.get("sqlcl", {})
        enabled = sq.get("enabled", True) and not args.skip_sqlcl
        log(f"\n--- {name}  ({ssh_target(vm)}:{vm.get('ssh_port', 22)}) ---")

        if args.dry_run:
            preview = {"sqlcl_ready": enabled, "wrapper": "~/.oracle-dba-skills/sqlcl-mcp.sh"}
            all_entries.update(mcp_entries(vm, key, remote, preview))
            summary_rows.append((name, "planned (sqlcl=%s)" % ("on" if enabled else "off")))
            continue

        if not key_auth_works(vm, key):
            if not install_key(vm, key) or not key_auth_works(vm, key):
                log(f"  ERROR: SSH key auth to {name} failed; skipping."); summary_rows.append((name, "ssh-failed")); continue
        log("  SSH key auth: OK")

        remote = deploy_repo(vm, key) or remote

        # collect credentials (interactive, once) — never stored / never in argv
        db_pwd, sudo_pwd = "", ""
        if enabled:
            du = sq.get("db_user", "")
            if du and not (sq.get("sysdba") and not sq.get("db_connect")):
                db_pwd = getpass.getpass(f"  DB password for {du} on {name} (blank = OS-auth / SYSDBA): ")
        if args.install_java:
            sudo_pwd = getpass.getpass(f"  sudo password on {name} for Java 17 install (blank to skip): ")

        summary = run_provision(vm, key, remote, env_block(vm, remote, args, db_pwd, sudo_pwd))
        all_entries.update(mcp_entries(vm, key, remote, summary))
        srow = (f"ops=ok, sqlcl={'ready' if summary.get('sqlcl_ready') else 'off'}, "
                f"conn={summary.get('conn_used') or 'none'}, selftest={summary.get('ops_selftest', '?')}")
        for n in summary.get("notes", []) or []:
            log(f"  NOTE: {n}")
        summary_rows.append((name, srow))

    if all_entries:
        merge_mcp_config(mcp_config, all_entries, args.dry_run)

    log("\n== Summary ==")
    for n, s in summary_rows:
        log(f"  {n}: {s}")
    if not args.dry_run:
        log("\nDone. Restart/relaunch Claude Code, then: claude mcp list")
        log("Per-VM tools are namespaced, e.g. oracle-dba-ops-<vm> and sqlcl-<vm>.")
        log("If a VM shows sqlcl=off: install Java 17 (re-run with --install-java) and ensure DB creds/listener, then re-run.")


if __name__ == "__main__":
    main()
