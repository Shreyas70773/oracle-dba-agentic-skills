#!/usr/bin/env bash
# Install + validate oracle-dba-super (npx-skills style) on Linux/macOS.
#
#   install.sh [--dest DIR] [--register-mcp] [--validate-only] [--execute]
#
#   --dest DIR        target skills dir (default: $HOME/.claude/skills/oracle-dba-super)
#   --register-mcp    register the sqlcl + oracle-dba-ops MCP servers via bootstrap
#   --validate-only   skip install/copy; just run the validation suite against this tree
#   --execute         let bootstrap actually apply (otherwise dry-run preview)
#
# Validation suite (no Oracle DB required): bash -n on every action .sh, the MCP self-test,
# and structural checks (24 domains, knowledge vendored, NOTICE present).
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/.claude/skills/oracle-dba-super"
REGISTER="no"; VALIDATE_ONLY="no"; EXEC=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dest) DEST="${2:?}"; shift 2 ;;
    --register-mcp) REGISTER="yes"; shift ;;
    --validate-only) VALIDATE_ONLY="yes"; shift ;;
    --execute) EXEC="--execute"; shift ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

PYBIN="$(command -v python3 || command -v python || true)"

# ---- install ----
if [ "$VALIDATE_ONLY" = "no" ] && [ "$SRC" != "$DEST" ]; then
  echo "== installing -> $DEST =="
  mkdir -p "$DEST"
  cp -r "$SRC/." "$DEST/"
  TREE="$DEST"
else
  TREE="$SRC"
fi

# ---- validate ----
echo "== validating $TREE =="
rc=0

echo "-- bash -n (action .sh) --"
sh_tot=0; sh_fail=0
while IFS= read -r f; do
  sh_tot=$((sh_tot+1)); bash -n "$f" 2>/dev/null || { sh_fail=$((sh_fail+1)); echo "  FAIL $f"; }
done < <(find "$TREE" -path "$TREE/knowledge" -prune -o -name '*.sh' -print)
echo "  bash -n: $((sh_tot-sh_fail))/$sh_tot OK"; [ "$sh_fail" -eq 0 ] || rc=1

echo "-- MCP self-test --"
if [ -n "$PYBIN" ]; then
  ( cd "$TREE/mcp-server" && "$PYBIN" selftest.py ) || rc=1
else
  echo "  SKIP: no python found (MCP server needs python3 at runtime)"; rc=1
fi

echo "-- structure --"
ndom=$(find "$TREE" -maxdepth 2 -name SKILL.md -not -path "$TREE/knowledge/*" -not -path "$TREE/SKILL.md" | wc -l)
[ "$ndom" -ge 24 ] && echo "  OK: $ndom action domains" || { echo "  FAIL: only $ndom domains"; rc=1; }
[ -d "$TREE/knowledge" ] && [ "$(find "$TREE/knowledge" -name '*.md' | wc -l)" -ge 100 ] && echo "  OK: knowledge vendored" || { echo "  FAIL: knowledge missing"; rc=1; }
[ -f "$TREE/NOTICE.md" ] && [ -f "$TREE/knowledge/UPL-LICENSE.txt" ] && echo "  OK: UPL NOTICE + license present" || { echo "  FAIL: NOTICE/license missing"; rc=1; }

# ---- register MCP servers ----
if [ "$REGISTER" = "yes" ]; then
  echo "== register MCP servers (bootstrap) =="
  "$TREE/bootstrap/bootstrap.sh" --register-mcp $EXEC || true
fi

echo
[ "$rc" -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$rc"
