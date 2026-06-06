#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | enable/disable Advanced Row (OLTP) compression on ONE table ; --dry-run default ; --execute to act
#
# Basic / OLTP (Advanced Row) compression implementation (L2). Sets the segment
# compression attribute and (optionally) ONLINE MOVE-rebuilds existing rows so they
# compress. Reversible: the disable action does NOCOMPRESS (+ optional re-expand MOVE).
#
# In-DB DDL runs through the SQLcl saved connection dba_ai_conn (wallet-backed). No
# SYSDBA, no plaintext credentials. The connection's user must own the table or hold
# ALTER on it (granted out of band per site policy). Advanced Row compression requires
# the Advanced Compression Option license on BOTH 19c and 23ai.
#
# Subcommands:
#   enable  --owner O --table T [--online yes|no]   set ROW STORE COMPRESS ADVANCED (+MOVE ONLINE if online=yes)
#   disable --owner O --table T [--online yes|no]   set NOCOMPRESS (+MOVE ONLINE to re-expand if online=yes)
#
# Idempotent: enable on an already-Advanced table -> no-op; disable on an already
# NOCOMPRESS table -> no-op (the SQL detects state and prints KEYVAL outcome=noop).
#
# Usage:
#   oltp_compression.sh enable  --owner HR --table ORDERS --online yes [--execute]
#   oltp_compression.sh disable --owner HR --table ORDERS --online yes [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="advanced-features"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  enable|disable) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected enable|disable)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
OWNER=""
TABLE=""
ONLINE="yes"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)  OWNER="${2:?}"; shift 2 ;;
    --table)  TABLE="${2:?}"; shift 2 ;;
    --online) ONLINE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="oltp-compress-$SUBCMD"

# ---- validate identifiers (no injection via owner/table) ----
validate_ident() {
  # $1 label, $2 value
  if [ -z "$2" ]; then
    echo "ERROR: --$1 is required." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --$1"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$2" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --$1 '$2' is not a valid Oracle identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier --$1"
    exit "$EX_USAGE"
  fi
}

ONLINE_UC="$(printf '%s' "$ONLINE" | tr '[:lower:]' '[:upper:]')"
case "$ONLINE_UC" in YES|NO) : ;; *) echo "ERROR: --online must be yes|no." >&2; exit "$EX_USAGE" ;; esac

require_dry_run "${ORIG_ARGS[@]}"
validate_ident owner "$OWNER"
validate_ident table "$TABLE"

OWNER_UC="$(printf '%s' "$OWNER" | tr '[:lower:]' '[:upper:]')"
TABLE_UC="$(printf '%s' "$TABLE" | tr '[:lower:]' '[:upper:]')"

if [ "$SUBCMD" = "enable" ]; then
  SQL_FILE="$SQL_DIR/oltp_compress_enable.sql"
  print_banner "$TIER" "REVERSIBLE" "enable OLTP/Advanced-Row compression ; --dry-run default ; --execute to act"
else
  SQL_FILE="$SQL_DIR/oltp_compress_disable.sql"
  print_banner "$TIER" "REVERSIBLE" "disable OLTP/Advanced-Row compression (rollback) ; --dry-run default ; --execute to act"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$SUBCMD" = "enable" ]; then
    echo "----- [dry-run] would run on \"$OWNER_UC\".\"$TABLE_UC\": ALTER TABLE ... ROW STORE COMPRESS ADVANCED${ONLINE_UC:+ (online_move=$ONLINE_UC)} -----" >&2
  else
    echo "----- [dry-run] would run on \"$OWNER_UC\".\"$TABLE_UC\": ALTER TABLE ... NOCOMPRESS${ONLINE_UC:+ (online_move=$ONLINE_UC)} -----" >&2
  fi
  echo "(idempotent: if the table is already in the requested state, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER_UC" table="$TABLE_UC" online="$ONLINE_UC" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: table exists (read-only probe via the saved connection).
oltp_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
    | grep -Eq '(^| )1( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "table $OWNER_UC.$TABLE_UC exists" -- oltp_precheck; then
  exit "$EX_PRECHECK"
fi

# Action: run the idempotent DDL SQL (it detects state and no-ops as needed).
if ! connect_db "$SKILL" "$TASK" "DEFINE TGT_OWNER=$OWNER_UC
DEFINE TGT_TABLE=$TABLE_UC
DEFINE ONLINE_MOVE=$ONLINE_UC
@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$OWNER_UC" table="$TABLE_UC" -- "$SUBCMD compression failed"
  exit "$EX_GENERAL"
fi

# Postcheck: compression state matches the intent.
if [ "$SUBCMD" = "enable" ]; then
  oltp_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT compression FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
      | grep -q 'ENABLED'
  }
  POST_DESC="$OWNER_UC.$TABLE_UC compression ENABLED"
else
  oltp_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT compression FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
      | grep -q 'DISABLED'
  }
  POST_DESC="$OWNER_UC.$TABLE_UC compression DISABLED"
fi

if ! postcheck "$SKILL" "$TASK" "$TIER" "$POST_DESC" -- oltp_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER_UC" table="$TABLE_UC" online="$ONLINE_UC" -- "OLTP compression $SUBCMD ensured"
exit "$EX_OK"
