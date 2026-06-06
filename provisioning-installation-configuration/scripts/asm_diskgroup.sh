#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; create=T2 (--dry-run default ; --execute to act)
#
# ASM disk group creation & status for Oracle 19c & 23ai Grid Infrastructure, EE.
# HOST/OS operation: ASM disk-group DDL MUST run on the local +ASM instance AS
# SYSASM. mechanism: script. This CANNOT go through SQLcl MCP / dba_ai_conn (which
# targets the RDBMS, not +ASM, and host/grid ops are blocked at restrict level 4).
# The wrapper connects with `sqlplus -S / as sysasm` using OS (grid OS group)
# authentication ONLY — never plaintext credentials. ORACLE_SID must point at the
# +ASM instance (e.g. +ASM, +ASM1) and ORACLE_HOME at the Grid Infrastructure home.
#
# *** AUTOMATION IS PARTIAL BY DESIGN ***
#   CREATE DISKGROUP is automated (idempotent). ADD/DROP DISK, rebalance-power
#   changes, MOUNT/DISMOUNT and DROP DISKGROUP are DESTRUCTIVE/structural (T3) and
#   live in references/runbooks.md#asm-dg-manage — never automated here.
#
# Idempotent: a mounted disk group of the same name -> no-op (exit 0). Re-runnable.
# Reversible: a freshly-created group can be dropped (T3 runbook).
#
# Usage:
#   asm_diskgroup.sh status                                                            # T1 read-only
#   asm_diskgroup.sh create --name DATA --redundancy EXTERNAL --disks "ORCL:DISK1,ORCL:DISK2" \
#       [--au-size 4] [--compat-asm 19.0.0.0] [--compat-rdbms 19.0.0.0] --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

# Run a SQL file on the local +ASM instance AS SYSASM (OS auth only, no creds).
asm_sqlplus() {
  local sqltext="$1"
  if ! command -v sqlplus >/dev/null 2>&1; then
    echo "ERROR: sqlplus not found on PATH (Grid Infrastructure ORACLE_HOME/bin not in PATH?)." >&2
    return "$EX_CONNECT"
  fi
  printf '%s\nEXIT\n' "$sqltext" | sqlplus -S -L / as sysasm 2>&1 | _odb_redact
  return "${PIPESTATUS[1]:-0}"
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|create) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|create)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
DG_NAME="" ; REDUNDANCY="EXTERNAL" ; DISKS="" ; AU_SIZE="4" ; COMPAT_ASM="19.0.0.0" ; COMPAT_RDBMS="19.0.0.0"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)         DG_NAME="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --redundancy)   REDUNDANCY="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --disks)        DISKS="${2:?}"; shift 2 ;;
    --au-size)      AU_SIZE="${2:?}"; shift 2 ;;
    --compat-asm)   COMPAT_ASM="${2:?}"; shift 2 ;;
    --compat-rdbms) COMPAT_RDBMS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "ASM disk group/disk status (read-only, AS SYSASM)"
  if ! asm_sqlplus "@$SQL_DIR/asm_status.sql"; then
    log_event "$SKILL" "asm-status" "$TIER" false fail code="$EX_CONNECT" -- "could not query +ASM (check ORACLE_SID=+ASM, SYSASM OS group)"
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "asm-status" "$TIER" false ok -- "ASM status reported"
  exit "$EX_OK"
fi

# ============================ CREATE (T2) ==================================
TIER="T2"
TASK="asm-dg-create"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,29}$'; }
if [ -z "$DG_NAME" ] || ! valid_ident "$DG_NAME"; then
  echo "ERROR: --name is required and must be a valid ASM disk group name." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --name"; exit "$EX_USAGE"
fi
case "$REDUNDANCY" in EXTERNAL|NORMAL|HIGH|FLEX|EXTENDED) : ;;
  *) echo "ERROR: --redundancy must be EXTERNAL|NORMAL|HIGH|FLEX|EXTENDED." >&2; exit "$EX_USAGE" ;; esac
if [ -z "$DISKS" ]; then
  echo "ERROR: --disks is required (comma-separated ASM disk paths/discovery strings)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --disks"; exit "$EX_USAGE"
fi
case "$AU_SIZE" in 1|2|4|8|16|32|64) : ;; *) echo "ERROR: --au-size must be 1|2|4|8|16|32|64 (MB)." >&2; exit "$EX_USAGE" ;; esac
# Reject quotes/credentials in the disk spec.
case "$DISKS" in *\'*|*/*@*) echo "ERROR: --disks must not contain quotes or credentials." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "bad disk spec"; exit "$EX_SECRET" ;; esac

# Turn CSV disk list into a quoted DISK clause: 'D1','D2'
DISK_SPEC="$(printf '%s' "$DISKS" | awk -F',' '{for(i=1;i<=NF;i++){gsub(/^ +| +$/,"",$i); printf (i>1?",":"") "\x27" $i "\x27"}}')"

print_banner "$TIER" "REVERSIBLE" "create ASM disk group $DG_NAME ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  cat >&2 <<EOF
----- [dry-run] would create ASM disk group (AS SYSASM on local +ASM) -----
  name          : $DG_NAME
  redundancy    : $REDUNDANCY
  disks         : $DISK_SPEC
  au_size       : ${AU_SIZE}M
  compatible.asm: $COMPAT_ASM   compatible.rdbms: $COMPAT_RDBMS
  SQL           : sql/asm_diskgroup_create.sql (CREATE DISKGROUP ...)
(idempotent: if a mounted disk group named $DG_NAME exists, the action is a no-op)
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop name="$DG_NAME" redundancy="$REDUNDANCY" -- "dry-run preview; --execute to create disk group"
  exit "$EX_OK"
fi

# Precheck: we can reach the +ASM instance AS SYSASM.
asm_precheck() { asm_sqlplus "SELECT instance_name FROM v\$instance;" | grep -qi '+ASM'; }
if ! precheck "$SKILL" "$TASK" "$TIER" "connected to a +ASM instance AS SYSASM" -- asm_precheck; then
  exit "$EX_PRECHECK"
fi

if ! asm_sqlplus "DEFINE DG_NAME=$DG_NAME
DEFINE REDUNDANCY=$REDUNDANCY
DEFINE DISK_SPEC=$DISK_SPEC
DEFINE AU_SIZE=$AU_SIZE
DEFINE COMPAT_ASM=$COMPAT_ASM
DEFINE COMPAT_RDBMS=$COMPAT_RDBMS
@$SQL_DIR/asm_diskgroup_create.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$DG_NAME" -- "create disk group failed"
  exit "$EX_GENERAL"
fi

# Postcheck: disk group is mounted.
asm_postcheck() {
  asm_sqlplus "SELECT state FROM v\$asm_diskgroup WHERE UPPER(name)=UPPER('$DG_NAME');" | grep -Eqi 'MOUNTED|CONNECTED'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "disk group $DG_NAME mounted" -- asm_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok name="$DG_NAME" redundancy="$REDUNDANCY" -- "ASM disk group created and mounted"
exit "$EX_OK"
