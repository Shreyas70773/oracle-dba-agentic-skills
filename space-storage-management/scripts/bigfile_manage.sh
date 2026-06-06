#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; resize/autoextend=T2 (--dry-run default ; --execute)
#
# bigfile_manage.sh - Manage a BIGFILE tablespace's single datafile via the SQLcl
# saved connection dba_ai_conn (wallet). In-DB DDL lives in sql/bigfile_manage.sql.
#
# Subcommands:
#   info       (T1, OBSERVE)   print the bigfile's size/autoextend. Read-only, runs now.
#   resize     (T2, REVERSIBLE) GROW the bigfile to an absolute size (--size 80G).
#                              GROW-ONLY: target <= current -> NOOP. (Shrinking a datafile is
#                              destructive/structural -> references/runbooks.md#datafile-segment-shrink, T3.)
#   autoextend (T2, REVERSIBLE) set AUTOEXTEND ON NEXT <inc> MAXSIZE <max>.
#
# Idempotent: resize to same/lower size = NOOP; identical autoextend settings = NOOP.
# Refuses if the tablespace is not bigfile. --dry-run is the default for resize/autoextend.
#
# Args:
#   --name NAME              bigfile tablespace name (required)
#   --size SIZE              absolute target size for resize (e.g. 80G)
#   --next INC               autoextend increment (e.g. 1G)
#   --max  MAX               autoextend maxsize (e.g. 200G or UNLIMITED)
#   --execute | --dry-run
#
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.

set -euo pipefail

SKILL="storage"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  info|resize|autoextend) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected info|resize|autoextend)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
TS_NAME=""; BF_SIZE=""; AE_NEXT=""; AE_MAX=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name) TS_NAME="${2:?}"; shift 2 ;;
    --size) BF_SIZE="${2:?}"; shift 2 ;;
    --next) AE_NEXT="${2:?}"; shift 2 ;;
    --max)  AE_MAX="${2:?}";  shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

validate_name() {
  if [ -z "$TS_NAME" ]; then
    echo "ERROR: --name is required." >&2
    log_event "$SKILL" "bf-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$TS_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --name '$TS_NAME' is not a valid identifier." >&2
    log_event "$SKILL" "bf-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid tablespace name"
    exit "$EX_USAGE"
  fi
}
validate_size() {
  # accept <int>[KMGT] or UNLIMITED (for max only)
  local v="$1" allow_unl="${2:-no}"
  if [ "$allow_unl" = "yes" ] && [ "$(printf '%s' "$v" | tr '[:lower:]' '[:upper:]')" = "UNLIMITED" ]; then return 0; fi
  printf '%s' "$v" | grep -Eqi '^[0-9]+[KMGT]$'
}

# ============================ INFO (T1) ====================================
if [ "$SUBCMD" = "info" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "bigfile info (read-only)"
  validate_name
  if ! connect_db "$SKILL" "bf-info" "DEFINE TS_NAME=$TS_NAME
DEFINE BF_OP=INFO
DEFINE BF_SIZE=0
DEFINE AE_NEXT=0
DEFINE AE_MAX=0
@$SQL_DIR/bigfile_manage.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "bf-info" "$TIER" false ok name="$TS_NAME" -- "bigfile info reported"
  exit "$EX_OK"
fi

# ============================ RESIZE / AUTOEXTEND (T2) =====================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
validate_name

if [ "$SUBCMD" = "resize" ]; then
  TASK="bf-resize"
  print_banner "$TIER" "REVERSIBLE" "GROW bigfile tablespace ; --dry-run default ; --execute to act"
  if ! validate_size "$BF_SIZE" no; then
    echo "ERROR: --size SIZE (e.g. 80G) is required for resize." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --size"
    exit "$EX_USAGE"
  fi
  BF_OP="RESIZE"; AE_NEXT="0"; AE_MAX="0"
elif [ "$SUBCMD" = "autoextend" ]; then
  TASK="bf-autoextend"
  print_banner "$TIER" "REVERSIBLE" "set bigfile autoextend ; --dry-run default ; --execute to act"
  if ! validate_size "$AE_NEXT" no || ! validate_size "$AE_MAX" yes; then
    echo "ERROR: --next INC (e.g. 1G) and --max MAX (e.g. 200G|UNLIMITED) are required for autoextend." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --next/--max"
    exit "$EX_USAGE"
  fi
  BF_OP="AUTOEXTEND"; BF_SIZE="0"
fi

DEFINES="DEFINE TS_NAME=$TS_NAME
DEFINE BF_OP=$BF_OP
DEFINE BF_SIZE=${BF_SIZE:-0}
DEFINE AE_NEXT=${AE_NEXT:-0}
DEFINE AE_MAX=${AE_MAX:-0}"

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$BF_OP" = "RESIZE" ]; then
    echo "----- [dry-run] would GROW bigfile '$TS_NAME' to $BF_SIZE (no-op if already >=) -----" >&2
  else
    echo "----- [dry-run] would set autoextend on '$TS_NAME' NEXT $AE_NEXT MAXSIZE $AE_MAX -----" >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop name="$TS_NAME" op="$BF_OP" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# ---- precheck: tablespace exists and IS bigfile ----
bf_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT bigfile FROM dba_tablespaces WHERE tablespace_name=UPPER('$TS_NAME');" \
    | grep -qi 'YES'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "$TS_NAME exists and is bigfile" -- bf_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- act ----
if ! connect_db "$SKILL" "$TASK" "$DEFINES
@$SQL_DIR/bigfile_manage.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$TS_NAME" op="$BF_OP" -- "bigfile $BF_OP failed"
  exit "$EX_GENERAL"
fi

# ---- postcheck ----
if [ "$BF_OP" = "AUTOEXTEND" ]; then
  bf_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT autoextensible FROM dba_data_files WHERE tablespace_name=UPPER('$TS_NAME');" \
      | grep -qi 'YES'
  }
  POST_DESC="autoextend ON for $TS_NAME"
else
  # resize: verify file exists for the tablespace (size grew or no-op); cheap sanity check.
  bf_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM dba_data_files WHERE tablespace_name=UPPER('$TS_NAME');" \
      | grep -Eq '(^| )1( |$)'
  }
  POST_DESC="bigfile $TS_NAME present after resize"
fi
if ! postcheck "$SKILL" "$TASK" "$TIER" "$POST_DESC" -- bf_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false "bigfile_${BF_OP,,}" 1
log_event "$SKILL" "$TASK" "$TIER" false ok name="$TS_NAME" op="$BF_OP" -- "bigfile $BF_OP applied and verified"
exit "$EX_OK"
