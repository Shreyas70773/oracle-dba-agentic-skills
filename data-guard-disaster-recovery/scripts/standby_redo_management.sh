#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | assess=T1 read-only ; add=T2 (--dry-run default ; --execute to act)
#
# Standby Redo Log (SRL) management for Oracle 19c & 23ai, EE, Data Guard.
#
# WHY: Real-time apply and LGWR ASYNC/SYNC transport require correctly sized SRLs
# on the STANDBY (and best practice: on the PRIMARY too, so it is ready to become a
# standby after switchover). DG best practice:
#   SRL groups per thread = (online redo groups per thread) + 1
#   each SRL member size = the LARGEST online redo log (exact match).
#
# Subcommands:
#   assess                         (T1, OBSERVE) report SRL vs online-log layout, runs immediately.
#   add --group N --thread T --bytes B --member PATH
#                                  (T2, REVERSIBLE) add ONE standby redo log group.
#                                  Idempotent: group already present -> no-op.
#                                  --dry-run is DEFAULT; --execute to act.
#
# Adding an SRL does NOT interrupt redo apply and a quiescent SRL can later be
# dropped, so this is reversible (T2), not destructive (T3).
#
# In-DB DDL runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. The dba_ai_conn user must hold ALTER DATABASE
# (granted out of band per site policy).
#
# Usage:
#   standby_redo_management.sh assess
#   standby_redo_management.sh add --group 21 --thread 1 --bytes 209715200 --member +REDO [--execute]
#   standby_redo_management.sh add --group 21 --thread 1 --bytes 209715200 \
#       --member /u02/oradata/STBY/srl21.log [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  assess|add) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected assess|add)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

SRL_GROUP=""
SRL_THREAD="1"
SRL_BYTES=""
SRL_MEMBER=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --group)   SRL_GROUP="${2:?}"; shift 2 ;;
    --thread)  SRL_THREAD="${2:?}"; shift 2 ;;
    --bytes)   SRL_BYTES="${2:?}"; shift 2 ;;
    --member)  SRL_MEMBER="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ============================ ASSESS (T1) ==================================
if [ "$SUBCMD" = "assess" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "assess standby redo log layout (read-only)"
  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "srl-assess" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
    exit "$EX_CONNECT"
  fi
  if ! connect_db "$SKILL" "srl-assess" "@$SQL_DIR/standby_redo_assess.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "srl-assess" "$TIER" false ok -- "standby redo log layout reported"
  exit "$EX_OK"
fi

# ============================ ADD (T2) =====================================
TIER="T2"
TASK="srl-add"
print_banner "$TIER" "REVERSIBLE" "add standby redo log group ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# ---- validate args ----
is_uint() { printf '%s' "$1" | grep -Eq '^[0-9]+$'; }
for pair in "GROUP:$SRL_GROUP" "THREAD:$SRL_THREAD" "BYTES:$SRL_BYTES"; do
  name="${pair%%:*}"; val="${pair#*:}"
  if [ -z "$val" ]; then
    echo "ERROR: --$(printf '%s' "$name" | tr 'A-Z' 'a-z') is required for 'add'." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --$name"
    exit "$EX_USAGE"
  fi
  if ! is_uint "$val"; then
    echo "ERROR: --$(printf '%s' "$name" | tr 'A-Z' 'a-z') must be a positive integer (got '$val')." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad integer for --$name"
    exit "$EX_USAGE"
  fi
done
if [ -z "$SRL_MEMBER" ]; then
  echo "ERROR: --member is required for 'add' (e.g. +REDO for ASM/OMF, or a full path)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --member"
  exit "$EX_USAGE"
fi
# Guard against credential-looking member values.
case "$SRL_MEMBER" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --member looks like it contains a credential; pass a file path or ASM disk group only." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-looking member rejected"
    exit "$EX_SECRET" ;;
esac

DEFINES="SRL_GROUP=$SRL_GROUP
DEFINE SRL_THREAD=$SRL_THREAD
DEFINE SRL_BYTES=$SRL_BYTES
DEFINE SRL_MEMBER=$SRL_MEMBER"

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run on dba_ai_conn -----" >&2
  if [ "${SRL_MEMBER:0:1}" = "+" ]; then
    echo "ALTER DATABASE ADD STANDBY LOGFILE THREAD $SRL_THREAD GROUP $SRL_GROUP SIZE $SRL_BYTES;" >&2
  else
    echo "ALTER DATABASE ADD STANDBY LOGFILE THREAD $SRL_THREAD GROUP $SRL_GROUP ('$SRL_MEMBER') SIZE $SRL_BYTES;" >&2
  fi
  echo "(idempotent: if group $SRL_GROUP already exists as a standby log, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop group="$SRL_GROUP" thread="$SRL_THREAD" bytes="$SRL_BYTES" \
    -- "dry-run preview; --execute to add standby redo log"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck: SRL size should match the largest online redo log (warn-but-proceed is
# wrong here; mismatched SRLs are silently ignored by transport, so we BLOCK).
srl_precheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/standby_redo_assess.sql")" || return 1
  local online_mb want_mb
  online_mb="$(printf '%s\n' "$out" | grep -Eo 'KEYVAL online_max_mb=[0-9]+' | head -n1 | cut -d= -f2)"
  want_mb=$(( SRL_BYTES / 1048576 ))
  [ -n "$online_mb" ] || return 1
  [ "$online_mb" -eq "$want_mb" ]
}
if ! precheck "$SKILL" "$TASK" "$TIER" "SRL size matches largest online redo log" -- srl_precheck; then
  echo "ERROR: --bytes does not match the largest online redo log size. SRLs MUST match exactly" >&2
  echo "       or transport silently ignores them. Run 'assess' to see online_max_mb." >&2
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/standby_redo_add.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" group="$SRL_GROUP" -- "add standby redo log failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the group now exists as a STANDBY log.
srl_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM v\$standby_log WHERE group# = $SRL_GROUP;" \
    | grep -Eq '(^| )1( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "standby redo log group $SRL_GROUP present" -- srl_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false srl_group_added "$SRL_GROUP"
log_event "$SKILL" "$TASK" "$TIER" false ok group="$SRL_GROUP" thread="$SRL_THREAD" -- "standby redo log ensured"
exit "$EX_OK"
