#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Flashback Query / Flashback Version Query (no changes)
#
# Inspect a PAST state of a table using AS OF (point-in-time) or VERSIONS BETWEEN
# (row-version history) — the safe "look before you leap" step before any mutating
# flashback (table / drop / transaction) or the T3 FLASHBACK DATABASE runbook.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Read-only: this is a T1 action and runs immediately.
#
# Usage:
#   flashback_query.sh --owner HR --table EMPLOYEES \
#       --asof "TIMESTAMP (SYSTIMESTAMP - INTERVAL '15' MINUTE)" [--where "EMP_ID=42"]
#   flashback_query.sh --owner HR --table EMPLOYEES --versions \
#       [--vstart "SCN 12345678"] [--vend "MAXVALUE"] [--where "EMP_ID=42"]
#
# Notes:
#   * --asof and --versions are mutually exclusive (default is --asof if neither given,
#     but then --asof requires an expression).
#   * The AS OF / VERSIONS expressions are operator-supplied and passed verbatim so you
#     control SCN vs TIMESTAMP. --owner/--table are validated as Oracle identifiers.
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

OWNER="" TABLE="" MODE="asof" ASOF="" WHERE="1=1" VSTART="MINVALUE" VEND="MAXVALUE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)    OWNER="${2:?}"; shift 2 ;;
    --table)    TABLE="${2:?}"; shift 2 ;;
    --asof)     MODE="asof"; ASOF="${2:?}"; shift 2 ;;
    --versions) MODE="versions"; shift ;;
    --vstart)   VSTART="${2:?}"; shift 2 ;;
    --vend)     VEND="${2:?}"; shift 2 ;;
    --where)    WHERE="${2:?}"; shift 2 ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TASK="fb-query"
TIER="T1"
print_banner "$TIER" "OBSERVE" "read-only flashback query (AS OF / VERSIONS)"

# Validate identifiers (block injection through owner/table).
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$TABLE" ]; then
  echo "ERROR: --owner and --table are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "missing --owner/--table"
  usage; exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$TABLE"; then
  echo "ERROR: --owner/--table must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid owner/table identifier"
  exit "$EX_USAGE"
fi
if [ "$MODE" = "asof" ] && [ -z "$ASOF" ]; then
  echo "ERROR: --asof requires an expression (or use --versions)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "asof mode without expression"
  exit "$EX_USAGE"
fi

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# DEFINE all substitution vars then run the SQL through the sanctioned connect_db helper.
DEFINES="DEFINE FB_OWNER=$OWNER
DEFINE FB_TABLE=$TABLE
DEFINE FB_MODE=$MODE
DEFINE FB_ASOF=$ASOF
DEFINE FB_PRED=$WHERE
DEFINE FB_VSTART=$VSTART
DEFINE FB_VEND=$VEND
@$SQL_DIR/flashback_query.sql"

if ! connect_db "$SKILL" "$TASK" "$DEFINES"; then
  exit "$EX_CONNECT"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" table="$TABLE" mode="$MODE" -- "flashback query reported"
exit "$EX_OK"
