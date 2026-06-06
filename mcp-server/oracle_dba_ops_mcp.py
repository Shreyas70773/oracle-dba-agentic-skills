#!/usr/bin/env python3
"""
oracle-dba-ops MCP server  —  guarded host-operation gateway for oracle-dba-super.

WHY THIS EXISTS
  The official SQLcl MCP server handles in-database SQL/PL-SQL, but defaults to restrict level 4
  and CANNOT run host commands (RMAN, Data Pump binaries, dgmgrl, srvctl, AHF/TFA, recovery, OS).
  This server fills that gap as a separate, purpose-built stdio MCP server.

DESIGN
  It is a TYPED, TIER-AWARE GATEWAY to the already-vetted action scripts in this library — it does
  NOT re-implement rman/expdp/etc. For any requested action it resolves
  <ROOT>/<domain>/scripts/<action>.{sh|ps1}, reads the risk tier from that script's own
  `# TIER: Tx` banner (single source of truth), then enforces the autonomy policy:
    * T1 (read-only)   -> runs immediately.
    * T2 (reversible)  -> runs with --dry-run by DEFAULT; runs for real only when execute=true
                          (the underlying script also enforces its own dry-run default).
    * T3 (destructive/recovery/HA/structural) -> NEVER auto-runs. Refuses and returns the
                          domain's runbook pointer unless a valid human approval token is supplied;
                          T3 work is runbook-only by policy.
  Hardening (OWASP MCP05 / CWE-78): binaries are spawned directly with discrete args (shell=False);
  shell metacharacters and path traversal are rejected; only paths under ROOT are runnable.
  Credentials are never handled here (in-DB auth lives in the SQLcl wallet).

  Zero third-party dependencies: pure Python 3 stdlib, newline-delimited JSON-RPC 2.0 over stdio.

ENV
  ODB_SKILL_ROOT      root of the oracle-dba-super tree (default: parent of this file's dir)
  ODB_APPROVAL_TOKEN  operator-supplied T3 approval token/ticket (or pass per-call)
  ODB_APPROVAL_PATTERN regex a token must match (default ^[A-Za-z0-9._-]{4,}$)
  ODB_LOG_ROOT        log dir (default /var/log/oracle-dba on POSIX, C:/ProgramData/oracle-dba/logs on Windows)
  ODB_OPS_NOEXEC      if set to "1", never spawn — return the decision + resolved argv (for self-test)
  ODB_OPS_TIMEOUT     subprocess timeout seconds (default 900)
"""
import os
import re
import sys
import json
import shlex
import subprocess
from datetime import datetime, timezone
from pathlib import Path

SERVER_NAME = "oracle-dba-ops"
SERVER_VERSION = "1.0.0"
DEFAULT_PROTOCOL = "2024-11-05"

HERE = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("ODB_SKILL_ROOT", str(HERE.parent))).resolve()
IS_WIN = os.name == "nt"
NOEXEC = os.environ.get("ODB_OPS_NOEXEC") == "1"
TIMEOUT = int(os.environ.get("ODB_OPS_TIMEOUT", "900"))
LOG_ROOT = Path(os.environ.get(
    "ODB_LOG_ROOT",
    "C:/ProgramData/oracle-dba/logs" if IS_WIN else "/var/log/oracle-dba"))

RESERVED_DIRS = {"_common", "knowledge", "references", "bootstrap", "mcp-server"}
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")           # domain / action names
TIER_RE = re.compile(r"(?:#\s*|\.SYNOPSIS\s*)?\bTIER:\s*(T[123])", re.IGNORECASE)
META = set(";&|`$<>\n\r")                                       # rejected shell metacharacters
META_SEQ = ("$(", "&&", "||", "`", ">>", "<<")
TOKEN_PATTERN = re.compile(os.environ.get("ODB_APPROVAL_PATTERN", r"^[A-Za-z0-9._-]{4,}$"))
TOKEN_PLACEHOLDERS = {"", "CHANGE_ME", "TODO", "placeholder", "none", "None", "NONE"}


def _ts():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def log_event(task, tier, outcome, **extra):
    """Best-effort structured log line (never raises)."""
    try:
        d = LOG_ROOT / SERVER_NAME
        d.mkdir(parents=True, exist_ok=True)
        rec = {"ts": _ts(), "skill": SERVER_NAME, "task": task, "tier": tier, "outcome": outcome}
        rec.update(extra)
        with open(d / f"{SERVER_NAME}.log", "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")
    except Exception:
        pass


def list_domains():
    out = []
    for p in sorted(ROOT.iterdir()):
        if p.is_dir() and p.name not in RESERVED_DIRS and not p.name.startswith("."):
            if (p / "SKILL.md").exists():
                out.append(p.name)
    return out


def _safe(name):
    return isinstance(name, str) and bool(NAME_RE.match(name))


def resolve_script(domain, action):
    """Return (path, kind) for <domain>/scripts/<action>.{sh|ps1}, or (None, reason)."""
    if not _safe(domain) or not _safe(action):
        return None, "invalid domain/action name (allowed: letters, digits, _ and -)"
    base = (ROOT / domain / "scripts").resolve()
    ext = ".ps1" if IS_WIN else ".sh"
    for cand in (base / f"{action}{ext}", base / "checks" / f"{action}{ext}"):
        cand = cand.resolve()
        # containment: the resolved path must live under ROOT (defeat traversal/symlink escape)
        try:
            cand.relative_to(ROOT)
        except ValueError:
            return None, "resolved path escapes the skill root"
        if cand.is_file():
            return cand, ("ps1" if IS_WIN else "sh")
    return None, f"no action '{action}' in domain '{domain}' (looked for {action}{ext})"


def parse_tier(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            head = "".join(fh.readline() for _ in range(12))
        m = TIER_RE.search(head)
        return m.group(1).upper() if m else "T2"   # conservative default
    except Exception:
        return "T2"


def reject_args(args):
    for a in args:
        if not isinstance(a, str):
            return "all args must be strings"
        if any(c in META for c in a) or any(s in a for s in META_SEQ):
            return f"argument rejected (shell metacharacter): {a!r}"
    return None


def token_ok(token):
    if token in TOKEN_PLACEHOLDERS or token is None:
        return False
    return bool(TOKEN_PATTERN.match(token))


def list_actions(domain):
    if not _safe(domain):
        return None
    base = ROOT / domain / "scripts"
    if not base.is_dir():
        return []
    ext = ".ps1" if IS_WIN else ".sh"
    acts = []
    for p in sorted(base.rglob(f"*{ext}")):
        path, _ = resolve_script(domain, p.stem)
        tier = parse_tier(p)
        acts.append({"action": p.stem, "tier": tier, "kind": ext.lstrip(".")})
    # de-dup by action name (a .sh and checks/.sh could collide names)
    seen, uniq = set(), []
    for a in acts:
        if a["action"] in seen:
            continue
        seen.add(a["action"]); uniq.append(a)
    return uniq


def read_runbook(domain):
    if not _safe(domain):
        return None
    rb = (ROOT / domain / "references" / "runbooks.md").resolve()
    try:
        rb.relative_to(ROOT)
    except ValueError:
        return None
    if rb.is_file():
        return rb.read_text(encoding="utf-8", errors="replace")
    return None


def build_argv(path, kind, tier, args, execute):
    flag = []
    if tier == "T2":
        flag = (["--execute"] if not IS_WIN else ["-Execute"]) if execute else \
               (["--dry-run"] if not IS_WIN else ["-DryRun"])
    # T1: no tier flag (read-only scripts). T3 never reaches here.
    if kind == "ps1":
        argv = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(path)] + args + flag
    else:
        argv = ["bash", str(path)] + args + flag
    return argv


def run_action(domain, action, args=None, execute=False, approval_token=""):
    args = args or []
    bad = reject_args(args)
    if bad:
        log_event(f"{domain}:{action}", "?", "blocked", reason=bad)
        return {"ok": False, "text": f"REJECTED: {bad}"}
    path, why = resolve_script(domain, action)
    if path is None:
        return {"ok": False, "text": f"REJECTED: {why}"}
    tier = parse_tier(path)

    if tier == "T3":
        # Destructive/recovery/HA/structural: never auto-run. Point to the runbook.
        rb = ROOT / domain / "references" / "runbooks.md"
        tok = approval_token or os.environ.get("ODB_APPROVAL_TOKEN", "")
        if not token_ok(tok):
            log_event(f"{domain}:{action}", tier, "blocked", reason="T3 no approval token")
            return {"ok": False, "text":
                    f"TIER-3 BLOCKED (no valid approval token). This is destructive/recovery/HA/"
                    f"structural and is runbook-only.\n  RUNBOOK: {rb}\n"
                    f"Supply approval_token (or set ODB_APPROVAL_TOKEN) only after the runbook's "
                    f"pre-flight checks, and prefer human execution of T3 steps."}
        # Token accepted: still do NOT improvise — direct the operator to the runbook procedure.
        log_event(f"{domain}:{action}", tier, "blocked", reason="T3 token present; runbook-only by policy")
        return {"ok": False, "text":
                f"TIER-3 action with a valid token. By policy this gateway still does NOT auto-execute "
                f"T3; follow the runbook with operator authority.\n  RUNBOOK: {rb}"}

    argv = build_argv(path, "ps1" if IS_WIN else "sh", tier, args, execute)
    decision = "execute" if (tier == "T2" and execute) else ("dry-run" if tier == "T2" else "run(read-only)")

    if NOEXEC:
        log_event(f"{domain}:{action}", tier, "noop", decision=decision, noexec=True)
        return {"ok": True, "text":
                f"[NOEXEC] tier={tier} decision={decision}\nwould run: {shlex.join(argv)}"}

    try:
        proc = subprocess.run(argv, shell=False, capture_output=True, text=True, timeout=TIMEOUT)
        log_event(f"{domain}:{action}", tier, "ok" if proc.returncode == 0 else "fail",
                  decision=decision, rc=proc.returncode)
        body = (proc.stdout or "") + (("\n[stderr]\n" + proc.stderr) if proc.stderr else "")
        head = f"tier={tier} decision={decision} rc={proc.returncode}\n"
        return {"ok": proc.returncode == 0, "text": head + body[:60000]}
    except FileNotFoundError as e:
        return {"ok": False, "text": f"interpreter/binary not found: {e}"}
    except subprocess.TimeoutExpired:
        log_event(f"{domain}:{action}", tier, "fail", reason="timeout")
        return {"ok": False, "text": f"TIMEOUT after {TIMEOUT}s"}


# --------------------------- MCP tool surface ---------------------------
TOOLS = [
    {"name": "list_domains",
     "description": "List the executable Oracle DBA action domains available on this host.",
     "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False}},
    {"name": "list_actions",
     "description": "List the runnable actions (scripts) in a domain, each with its risk tier (T1/T2/T3).",
     "inputSchema": {"type": "object", "additionalProperties": False,
                     "properties": {"domain": {"type": "string"}}, "required": ["domain"]}},
    {"name": "describe_action",
     "description": "Show a domain action's header/usage and its risk tier, without running it.",
     "inputSchema": {"type": "object", "additionalProperties": False,
                     "properties": {"domain": {"type": "string"}, "action": {"type": "string"}},
                     "required": ["domain", "action"]}},
    {"name": "read_runbook",
     "description": "Return the domain's Tier-3 runbook (references/runbooks.md) for planning recovery/HA/destructive work. Read-only.",
     "inputSchema": {"type": "object", "additionalProperties": False,
                     "properties": {"domain": {"type": "string"}}, "required": ["domain"]}},
    {"name": "run_action",
     "description": ("Run a domain action under the autonomy policy. T1 runs read-only; T2 runs "
                     "--dry-run by default (set execute=true to act); T3 is refused and points to the "
                     "runbook (supply approval_token only per the runbook). Shell metacharacters and "
                     "path traversal are rejected; binaries spawn with shell=False."),
     "inputSchema": {"type": "object", "additionalProperties": False,
                     "properties": {
                         "domain": {"type": "string"},
                         "action": {"type": "string"},
                         "args": {"type": "array", "items": {"type": "string"}},
                         "execute": {"type": "boolean", "default": False},
                         "approval_token": {"type": "string"}},
                     "required": ["domain", "action"]}},
]

# Named convenience tools — discoverable, well-described wrappers over run_action (same tier guards,
# same dry-run/approval enforcement). Each maps to a verified action script.
NAMED = [
    # T1 read-only
    ("db_health",         "routine-maintenance",            "health_check",          "T1", "Standard database health-check report (read-only)."),
    ("backup_status",     "backup-and-recovery",            "check_backup_status",   "T1", "RMAN backup job status & verification (read-only)."),
    ("dataguard_status",  "data-guard-disaster-recovery",   "dg_status",             "T1", "Data Guard transport/apply lag & role status (read-only)."),
    ("tablespace_usage",  "monitoring-alerting",            "check_tablespace_usage","T1", "Tablespace space-usage check (read-only)."),
    ("alert_log_scan",    "monitoring-alerting",            "check_alert_log",       "T1", "Scan the alert log for recent errors (read-only)."),
    ("blocking_locks",    "monitoring-alerting",            "check_blocking_locks",  "T1", "Report current blocking locks (read-only)."),
    ("perf_triage",       "performance-tuning-diagnostics", "perf_triage",           "T1", "First-response performance triage (read-only)."),
    ("audit_report",      "security-encryption-auditing",   "audit_report",          "T1", "Generate a security audit report (read-only)."),
    # T2 reversible (dry-run by default; pass execute=true to act)
    ("datapump_export",   "backup-and-recovery",            "datapump_export",       "T2", "Data Pump logical export. Dry-run by default; execute=true to act."),
    ("crosscheck_delete", "backup-and-recovery",            "crosscheck_delete",     "T2", "RMAN crosscheck + delete obsolete/expired within retention. Dry-run by default."),
    ("gather_stats",      "performance-tuning-diagnostics", "gather_stats",          "T2", "Gather optimizer statistics. Dry-run by default; execute=true to act."),
    ("recompile_invalid", "routine-maintenance",            "recompile_invalid",     "T2", "Recompile invalid objects (utlrp). Dry-run by default; execute=true to act."),
]
_NAMED_SCHEMA = {"type": "object", "additionalProperties": False, "properties": {
    "args": {"type": "array", "items": {"type": "string"}},
    "execute": {"type": "boolean", "default": False},
    "approval_token": {"type": "string"}}}
NAMED_MAP = {}
for _nm, _dom, _act, _tier, _desc in NAMED:
    NAMED_MAP[_nm] = (_dom, _act)
    TOOLS.append({"name": _nm, "description": f"[{_tier}] {_desc} (-> {_dom}/{_act})",
                  "inputSchema": _NAMED_SCHEMA})
TOOLS.append({"name": "rman_backup",
              "description": "[T2] RMAN backup; kind=full|incremental|archivelog. Dry-run by default; execute=true to act. (-> backup-and-recovery)",
              "inputSchema": {"type": "object", "additionalProperties": False, "properties": {
                  "kind": {"type": "string", "enum": ["full", "incremental", "archivelog"], "default": "full"},
                  "args": {"type": "array", "items": {"type": "string"}},
                  "execute": {"type": "boolean", "default": False},
                  "approval_token": {"type": "string"}}}})
RMAN_KIND = {"full": "rman_full_backup", "incremental": "rman_incremental_backup", "archivelog": "rman_archivelog_backup"}


def call_tool(name, a):
    if name == "list_domains":
        return _text("\n".join(list_domains()))
    if name == "list_actions":
        acts = list_actions(a.get("domain", ""))
        if acts is None:
            return _text("REJECTED: invalid domain name", is_error=True)
        return _text(json.dumps(acts, indent=2))
    if name == "describe_action":
        path, why = resolve_script(a.get("domain", ""), a.get("action", ""))
        if path is None:
            return _text(f"REJECTED: {why}", is_error=True)
        tier = parse_tier(path)
        try:
            head = "".join(open(path, encoding="utf-8", errors="replace").readline() for _ in range(40))
        except Exception as e:
            head = f"(could not read: {e})"
        return _text(f"tier={tier} path={path}\n\n{head}")
    if name == "read_runbook":
        rb = read_runbook(a.get("domain", ""))
        if rb is None:
            return _text("REJECTED: no runbook / invalid domain", is_error=True)
        return _text(rb[:120000])
    if name == "run_action":
        r = run_action(a.get("domain", ""), a.get("action", ""),
                       a.get("args", []), bool(a.get("execute", False)),
                       a.get("approval_token", ""))
        return _text(r["text"], is_error=not r["ok"])
    if name in NAMED_MAP:
        dom, act = NAMED_MAP[name]
        r = run_action(dom, act, a.get("args", []), bool(a.get("execute", False)), a.get("approval_token", ""))
        return _text(r["text"], is_error=not r["ok"])
    if name == "rman_backup":
        act = RMAN_KIND.get(a.get("kind", "full"))
        if not act:
            return _text("kind must be full|incremental|archivelog", is_error=True)
        r = run_action("backup-and-recovery", act, a.get("args", []), bool(a.get("execute", False)), a.get("approval_token", ""))
        return _text(r["text"], is_error=not r["ok"])
    return _text(f"unknown tool: {name}", is_error=True)


def _text(s, is_error=False):
    return {"content": [{"type": "text", "text": s}], "isError": is_error}


# --------------------------- JSON-RPC stdio loop ---------------------------
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def reply(rid, result=None, error=None):
    msg = {"jsonrpc": "2.0", "id": rid}
    if error is not None:
        msg["error"] = error
    else:
        msg["result"] = result
    send(msg)


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        method = req.get("method")
        rid = req.get("id")
        params = req.get("params") or {}

        if method == "initialize":
            proto = params.get("protocolVersion", DEFAULT_PROTOCOL)
            reply(rid, {
                "protocolVersion": proto,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                "instructions": ("Guarded gateway to oracle-dba-super action scripts. Honors the "
                                 "T1/T2/T3 tier policy; T3 is runbook-only. Call list_domains, then "
                                 "list_actions/describe_action, then run_action."),
            })
        elif method in ("notifications/initialized", "initialized", "notifications/cancelled"):
            continue  # notifications: no response
        elif method == "ping":
            reply(rid, {})
        elif method == "tools/list":
            reply(rid, {"tools": TOOLS})
        elif method == "tools/call":
            try:
                result = call_tool(params.get("name"), params.get("arguments") or {})
                reply(rid, result)
            except Exception as e:
                reply(rid, error={"code": -32603, "message": f"internal error: {e}"})
        elif method in ("shutdown",):
            reply(rid, {})
        elif method in ("exit",):
            break
        else:
            if rid is not None:
                reply(rid, error={"code": -32601, "message": f"method not found: {method}"})


if __name__ == "__main__":
    main()
