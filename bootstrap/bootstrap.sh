#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | VM bootstrap for oracle-dba-super on Linux ; --dry-run default ; --execute to act
#
# Prepares a database VM (or any host with SQLcl + Claude Code) to run this library natively:
#   1. Verify SQLcl >= 25.2 and a JRE 17/21 (MCP prerequisites).
#   2. Confirm the least-privilege saved connection exists (or print the exact save command).
#   3. Register the official SQLcl MCP server with Claude Code (idempotent).
#   4. Create the canonical log directory.
#   5. (optional) Install a domain's T1/T2 cron jobs.
#
# Safety: this NEVER takes a database password on the command line. Credentials are saved by the
# operator via `conn -save -savepwd` into ~/.dbtools (wallet-backed). Dry-run is the default.
#
# Usage:
#   bootstrap.sh [--sqlcl-bin /path/to/sql] [--conn dba_ai_conn] [--register-mcp]
#                [--cron <domain>] [--execute]
#
# Options:
#   --sqlcl-bin PATH  path to the sql binary (default: $ODB_SQLCL_BIN or 'sql' on PATH)
#   --conn NAME       SQLcl saved connection name the skills use (default: dba_ai_conn)
#   --register-mcp    register the SQLcl MCP server with Claude Code (`claude mcp add`)
#   --cron DOMAIN     install <domain>/cron/crontab.d into /etc/cron.d (T1/T2 jobs)
#   --execute         actually perform actions (otherwise preview only)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/prereq).

set -euo pipefail
SKILL="bootstrap"; TASK="vm-setup"; TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }
ORIG_ARGS=("$@")

SQLBIN="${ODB_SQLCL_BIN:-sql}"
CONN="dba_ai_conn"
DO_MCP="no"
CRON_DOMAIN=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --sqlcl-bin)   SQLBIN="${2:?}"; shift 2 ;;
    --conn)        CONN="${2:?}"; shift 2 ;;
    --register-mcp) DO_MCP="yes"; shift ;;
    --cron)        CRON_DOMAIN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "VM bootstrap ; --dry-run default ; --execute to act"

fail=0

# ---- 1. Verify SQLcl >= 25.2 ----
echo "== [1/5] SQLcl version ==" >&2
if command -v "$SQLBIN" >/dev/null 2>&1; then
  ver="$("$SQLBIN" -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1 || echo '0.0')"
  major="${ver%%.*}"; minor="${ver#*.}"
  if [ "${major:-0}" -gt 25 ] || { [ "${major:-0}" -eq 25 ] && [ "${minor:-0}" -ge 2 ]; }; then
    echo "  OK: SQLcl $ver ( >= 25.2 )" >&2
  else
    echo "  WARN: SQLcl $ver < 25.2 — MCP server requires 25.2+. Upgrade SQLcl." >&2; fail=1
  fi
else
  echo "  WARN: '$SQLBIN' not found on PATH. Install SQLcl 25.2+ and/or pass --sqlcl-bin." >&2; fail=1
fi

# ---- 2. Verify JRE 17/21 ----
echo "== [2/5] Java runtime ==" >&2
if command -v java >/dev/null 2>&1; then
  jver="$(java -version 2>&1 | head -1 | grep -oE '[0-9]+' | head -1 || echo 0)"
  if [ "${jver:-0}" -ge 17 ]; then echo "  OK: Java $jver ( >= 17 )" >&2
  else echo "  WARN: Java $jver < 17 — SQLcl MCP needs JRE 17 or 21. Set JAVA_HOME." >&2; fail=1; fi
else
  echo "  WARN: java not found. Install JRE 17 or 21 (or set JAVA_HOME for the MCP config)." >&2; fail=1
fi

# ---- 3. Confirm the saved connection (never handle the password here) ----
echo "== [3/5] Saved connection '$CONN' ==" >&2
if [ -e "$HOME/.dbtools/connections/$CONN.json" ] || [ -d "$HOME/.dbtools" ] && ls "$HOME/.dbtools" 2>/dev/null | grep -qi "$CONN"; then
  echo "  OK: a connection matching '$CONN' appears to exist in ~/.dbtools." >&2
else
  echo "  ACTION REQUIRED: save the least-privilege connection (password stored in the wallet/~.dbtools)." >&2
  echo "    Run this yourself (do NOT pass the password to bootstrap):" >&2
  echo "      $SQLBIN /nolog" >&2
  echo "      SQL> conn -save $CONN -savepwd <DBA_AI_USER>/<pwd>@//<host>:1521/<service>" >&2
  echo "    Create the user least-privilege first — see knowledge/security/privilege-management.md" >&2
  echo "    and knowledge/sqlcl/sqlcl-mcp-server.md (Security Considerations)." >&2
fi

# ---- 4. Register the SQLcl MCP server with Claude Code (idempotent) ----
echo "== [4/5] Claude Code MCP registration ==" >&2
abs_sql="$(command -v "$SQLBIN" 2>/dev/null || echo "$SQLBIN")"
if [ "$DO_MCP" = "yes" ]; then
  if command -v claude >/dev/null 2>&1; then
    if claude mcp list 2>/dev/null | grep -qi 'sqlcl'; then
      echo "  noop: an MCP server 'sqlcl' is already registered." >&2
    elif [ "$ODB_DRY_RUN" = true ]; then
      echo "  [dry-run] would run: claude mcp add sqlcl $abs_sql -- -mcp" >&2
    else
      claude mcp add sqlcl "$abs_sql" -- -mcp && echo "  OK: registered MCP server 'sqlcl'." >&2
    fi
    # also register the custom guarded host-ops MCP (gateway to the action scripts)
    ops_py="$ROOT_DIR/mcp-server/oracle_dba_ops_mcp.py"
    if claude mcp list 2>/dev/null | grep -qi 'oracle-dba-ops'; then
      echo "  noop: MCP server 'oracle-dba-ops' already registered." >&2
    elif [ "$ODB_DRY_RUN" = true ]; then
      echo "  [dry-run] would run: claude mcp add oracle-dba-ops python3 $ops_py" >&2
    else
      claude mcp add oracle-dba-ops python3 "$ops_py" && echo "  OK: registered MCP server 'oracle-dba-ops'." >&2
    fi
  else
    echo "  WARN: 'claude' CLI not found; add both manually to .mcp.json:" >&2
    echo '    {"mcpServers":{"sqlcl":{"command":"'"$abs_sql"'","args":["-mcp"]},"oracle-dba-ops":{"command":"python3","args":["'"$ROOT_DIR/mcp-server/oracle_dba_ops_mcp.py"'"]}}}' >&2
  fi
else
  echo "  skipped (pass --register-mcp to register sqlcl + oracle-dba-ops). Commands:" >&2
  echo "    claude mcp add sqlcl $abs_sql -- -mcp" >&2
  echo "    claude mcp add oracle-dba-ops python3 $ROOT_DIR/mcp-server/oracle_dba_ops_mcp.py" >&2
fi

# ---- 5. Canonical log directory ----
echo "== [5/5] Log directory /var/log/oracle-dba ==" >&2
if [ -d /var/log/oracle-dba ]; then
  echo "  noop: /var/log/oracle-dba exists." >&2
elif [ "$ODB_DRY_RUN" = true ]; then
  echo "  [dry-run] would: mkdir -p /var/log/oracle-dba (may need sudo)" >&2
else
  mkdir -p /var/log/oracle-dba 2>/dev/null && echo "  OK: created /var/log/oracle-dba." \
    || echo "  WARN: could not create /var/log/oracle-dba (try with sudo)." >&2
fi

# ---- optional cron install ----
if [ -n "$CRON_DOMAIN" ]; then
  echo "== [+] cron for domain '$CRON_DOMAIN' ==" >&2
  src="$ROOT_DIR/$CRON_DOMAIN/cron/crontab.d"
  if [ -f "$src" ]; then
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "  [dry-run] would install $src -> /etc/cron.d/oracle-dba-$CRON_DOMAIN" >&2
    else
      cp "$src" "/etc/cron.d/oracle-dba-$CRON_DOMAIN" 2>/dev/null \
        && echo "  OK: installed cron for $CRON_DOMAIN." || echo "  WARN: cron install failed (sudo?)." >&2
    fi
  else
    echo "  WARN: $src not found." >&2
  fi
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] preview complete. Re-run with --execute (and --register-mcp) to apply." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop conn="$CONN" -- "bootstrap preview"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok conn="$CONN" prereq_fail="$fail" -- "bootstrap applied"
fi
[ "$fail" -eq 0 ] && exit "$EX_OK" || exit "$EX_CONNECT"
