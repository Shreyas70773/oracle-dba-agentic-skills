#!/usr/bin/env python3
"""Self-test for oracle_dba_ops_mcp.py — drives the server over JSON-RPC in NOEXEC mode.

Validates the MCP handshake, tool surface, tier parsing from script banners, the
dry-run/execute decision, Tier-3 refusal (with and without an approval token), and
metacharacter / path-traversal rejection. No Oracle database or binaries required.
Exit code 0 = all pass.
"""
import os
import sys
import json
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SERVER = HERE / "oracle_dba_ops_mcp.py"
T3EXT = ".ps1" if os.name == "nt" else ".sh"
T3DEMO = ROOT / "backup-and-recovery" / "scripts" / ("t3demo" + T3EXT)

passed = 0
failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  PASS  {label}")
    else:
        failed += 1
        print(f"  FAIL  {label}  {detail}")


def main():
    # temp T3-bannered script to exercise the T3 refusal path (cleaned up at the end)
    T3DEMO.write_text("#!/usr/bin/env bash\n# TIER: T3 | DESTRUCTIVE | self-test demo only\nexit 0\n",
                      encoding="utf-8")
    env = dict(os.environ)
    env["ODB_SKILL_ROOT"] = str(ROOT)
    env["ODB_OPS_NOEXEC"] = "1"
    env.pop("ODB_APPROVAL_TOKEN", None)

    p = subprocess.Popen([sys.executable, str(SERVER)], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, env=env, text=True, bufsize=1)

    def rpc(method, params=None, rid=1, notify=False):
        msg = {"jsonrpc": "2.0", "method": method}
        if not notify:
            msg["id"] = rid
        if params is not None:
            msg["params"] = params
        p.stdin.write(json.dumps(msg) + "\n")
        p.stdin.flush()
        if notify:
            return None
        line = p.stdout.readline()
        return json.loads(line) if line.strip() else {}

    try:
        r = rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                               "clientInfo": {"name": "selftest", "version": "1"}})
        check("initialize -> serverInfo.name",
              r.get("result", {}).get("serverInfo", {}).get("name") == "oracle-dba-ops", r)
        rpc("notifications/initialized", notify=True)

        r = rpc("tools/list", rid=2)
        names = {t["name"] for t in r.get("result", {}).get("tools", [])}
        base = {"list_domains", "list_actions", "describe_action", "read_runbook", "run_action"}
        check("tools/list -> base + named tools (>=18)",
              base.issubset(names) and len(names) >= 18, f"n={len(names)}")

        def call(name, args, rid):
            r = rpc("tools/call", {"name": name, "arguments": args}, rid=rid)
            res = r.get("result", {})
            text = "".join(c.get("text", "") for c in res.get("content", []))
            return text, res.get("isError", False)

        text, _ = call("list_domains", {}, 3)
        doms = [d for d in text.splitlines() if d.strip()]
        check("list_domains -> >=24 incl backup-and-recovery",
              "backup-and-recovery" in doms and len(doms) >= 24, f"n={len(doms)}")

        text, _ = call("describe_action", {"domain": "backup-and-recovery", "action": "rman_full_backup"}, 4)
        check("describe_action rman_full_backup -> tier=T2", "tier=T2" in text, text[:120])

        text, _ = call("describe_action", {"domain": "backup-and-recovery", "action": "check_backup_status"}, 5)
        check("describe_action check_backup_status -> tier=T1", "tier=T1" in text, text[:120])

        text, _ = call("run_action", {"domain": "backup-and-recovery", "action": "rman_full_backup"}, 6)
        check("run_action T2 default -> dry-run", "decision=dry-run" in text, text[:160])

        text, _ = call("run_action", {"domain": "backup-and-recovery", "action": "rman_full_backup", "execute": True}, 7)
        check("run_action T2 execute -> execute", "decision=execute" in text, text[:160])

        text, err = call("run_action", {"domain": "backup-and-recovery", "action": "rman_full_backup", "args": ["x;rm -rf /"]}, 8)
        check("run_action metachar -> REJECTED", err and "REJECTED" in text, text[:160])

        text, err = call("run_action", {"domain": "../etc", "action": "passwd"}, 9)
        check("run_action bad domain name -> REJECTED", err and "REJECTED" in text, text[:160])

        text, err = call("run_action", {"domain": "backup-and-recovery", "action": "t3demo"}, 10)
        check("run_action T3 no token -> BLOCKED + runbook", err and "TIER-3 BLOCKED" in text and "RUNBOOK" in text, text[:160])

        text, err = call("run_action", {"domain": "backup-and-recovery", "action": "t3demo", "approval_token": "OPS-TICKET-4821"}, 11)
        check("run_action T3 with token -> still runbook-only", err and "does NOT auto-execute" in text, text[:160])

        text, _ = call("read_runbook", {"domain": "backup-and-recovery"}, 12)
        check("read_runbook -> returns runbook content", ("TIER 3" in text or "PITR" in text or "runbook" in text.lower()) and len(text) > 200, f"len={len(text)}")

        text, _ = call("backup_status", {}, 13)
        check("named backup_status -> T1 read-only", "tier=T1" in text and "run(read-only)" in text, text[:140])

        text, _ = call("rman_backup", {"kind": "full"}, 14)
        check("named rman_backup full -> dry-run", "decision=dry-run" in text and "rman_full_backup" in text, text[:160])

        text, _ = call("rman_backup", {"kind": "archivelog", "execute": True}, 15)
        check("named rman_backup archivelog execute", "decision=execute" in text and "rman_archivelog_backup" in text, text[:160])

        rpc("exit", notify=True)
    finally:
        try:
            p.stdin.close()
        except Exception:
            pass
        p.wait(timeout=10)
        if T3DEMO.exists():
            T3DEMO.unlink()

    print(f"\n{passed} passed, {failed} failed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
