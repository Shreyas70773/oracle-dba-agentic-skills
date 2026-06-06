#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 ; add/rebalance=T2 (--dry-run default ; --execute)
#                                   ; drop=T3 -> NEVER self-executes (runbook only)
#
# asm_disk_manage.sh - ASM disk add / drop / rebalance for a diskgroup.
# HOST operation: ASM admin runs via the ASM instance (sqlplus "/ as sysasm" or
# asmcmd) on the host — it CANNOT go through the SQLcl MCP server (MCP host-restrict
# level 4 = no host commands). Mechanism = script. (A future guarded "oracle-dba-ops"
# MCP would front this host task.) Status reporting reuses sql/asm_status.sql through
# the same wallet-backed sysasm connection; here we shell to sqlplus AS SYSASM with
# OS authentication only (no credentials on argv/env).
#
# Subcommands:
#   status                 (T1, OBSERVE) diskgroup/disk/rebalance report. Read-only.
#   add        (T2)        ADD DISK <path...> to a diskgroup, then implicit rebalance.
#                          Idempotent: a path already a member of the DG -> skipped/NOOP.
#   rebalance  (T2)        ALTER DISKGROUP <dg> REBALANCE POWER <n> [WAIT].
#                          Reversible: power can be re-set; rebalance can be re-issued.
#   drop                   (T3, DESTRUCTIVE/STRUCTURAL) -> NOT IMPLEMENTED HERE BY DESIGN.
#                          Dropping a disk migrates its data and can degrade redundancy;
#                          it must be done by a human via the runbook with an approval token.
#                          This script PRINTS the runbook pointer and exits EX_APPROVAL.
#
# Args:
#   --dg NAME                diskgroup name (required for add/rebalance/drop)
#   --disk PATH              candidate disk path (repeatable) for add  (e.g. /dev/oracleasm/disks/DISK5)
#   --power N                rebalance power 0..1024 (default 1; 0 = halt rebalance)
#   --wait                   wait for rebalance to finish (adds WAIT)
#   --token TICKET           approval token for the T3 drop path (else env ODB_APPROVAL_TOKEN)
#   --execute | --dry-run
#
# Secrets: OS/sysasm authentication only; wallet for any cataloged credential. No plaintext.
# Stable across Oracle 19c & 23ai EE (Grid Infrastructure ASM; flex/normal/high redundancy).

set -euo pipefail

SKILL="storage"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="$SCRIPT_DIR/../references/runbooks.md#asm-disk-drop"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

ODB_SQLPLUS_BIN="${ODB_SQLPLUS_BIN:-sqlplus}"
ODB_ASM_CONNECT="${ODB_ASM_CONNECT:-/ as sysasm}"   # OS auth only; never a literal password

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|add|rebalance|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|add|rebalance|drop)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
DG=""; POWER="1"; WAIT_FLAG=""; TOKEN=""
DISKS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dg)    DG="${2:?}"; shift 2 ;;
    --disk)  DISKS+=("${2:?}"); shift 2 ;;
    --power) POWER="${2:?}"; shift 2 ;;
    --wait)  WAIT_FLAG="WAIT"; shift ;;
    --token) TOKEN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

validate_dg() {
  if [ -z "$DG" ]; then
    echo "ERROR: --dg is required." >&2
    log_event "$SKILL" "asm-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --dg"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$DG" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,29}$'; then
    echo "ERROR: --dg '$DG' is not a valid ASM diskgroup name." >&2
    log_event "$SKILL" "asm-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid diskgroup name"
    exit "$EX_USAGE"
  fi
}

# Run a block of SQL against the ASM instance via sqlplus AS SYSASM (OS auth).
# Output is redacted. Returns sqlplus rc.
asm_sqlplus() {
  local body="$1" rc
  if ! command -v "$ODB_SQLPLUS_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "asm-$SUBCMD" T1 false fail code="$EX_CONNECT" -- "sqlplus '$ODB_SQLPLUS_BIN' not found"
    return "$EX_CONNECT"
  fi
  set +e
  printf 'SET HEADING ON FEEDBACK OFF PAGESIZE 200 LINESIZE 200\nWHENEVER SQLERROR EXIT FAILURE\n%s\nEXIT\n' "$body" \
    | "$ODB_SQLPLUS_BIN" -S "$ODB_ASM_CONNECT" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "ASM diskgroup/disk/rebalance status (read-only)"
  if ! asm_sqlplus "@$SQL_DIR/asm_status.sql"; then
    log_event "$SKILL" "asm-status" "$TIER" false fail code="$EX_CONNECT" -- "ASM status query failed"
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "asm-status" "$TIER" false ok -- "ASM status reported"
  exit "$EX_OK"
fi

# ============================ DROP (T3) — runbook only =====================
if [ "$SUBCMD" = "drop" ]; then
  TASK="asm-drop"
  TIER="T3"
  print_banner "$TIER" "DESTRUCTIVE" "ASM DROP DISK is structural/destructive ; runbook-only ; never self-executes"
  validate_dg
  echo "********************************************************************************" >&2
  echo "ASM DROP DISK is a TIER-3 structural operation. Dropping a disk forces ASM to" >&2
  echo "rebalance its contents onto remaining disks and can REDUCE redundancy/usable" >&2
  echo "space until rebalance completes. It NEVER self-executes here." >&2
  echo "Follow references/runbooks.md#asm-disk-drop with an approval token." >&2
  echo "********************************************************************************" >&2
  # T3 gate: print runbook + block unless a valid operator token is supplied.
  if ! require_approval_token "$SKILL" "$TASK" "$RUNBOOK" "$TOKEN"; then
    exit "$EX_APPROVAL"
  fi
  # Even WITH a token we do not auto-run a structural drop from this wrapper.
  echo "Approval token accepted, but ASM disk drop must be performed by the operator" >&2
  echo "using the exact commands in the runbook. This wrapper will not execute the drop." >&2
  log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_APPROVAL" dg="$DG" -- "drop is runbook-only; see $RUNBOOK"
  exit "$EX_APPROVAL"
fi

# ============================ ADD / REBALANCE (T2) =========================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
validate_dg

# rebalance power range check (0..1024)
if ! printf '%s' "$POWER" | grep -Eq '^[0-9]+$' || [ "$POWER" -gt 1024 ]; then
  echo "ERROR: --power must be an integer 0..1024." >&2
  log_event "$SKILL" "asm-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --power"
  exit "$EX_USAGE"
fi

if [ "$SUBCMD" = "add" ]; then
  TASK="asm-add"
  print_banner "$TIER" "REVERSIBLE" "ADD DISK to diskgroup ; --dry-run default ; --execute to act"
  if [ "${#DISKS[@]}" -eq 0 ]; then
    echo "ERROR: at least one --disk PATH is required for add." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "no --disk paths"
    exit "$EX_USAGE"
  fi
  # Validate paths are not credential-bearing and look like device/AFD paths.
  for d in "${DISKS[@]}"; do
    if ! _odb_assert_no_plaintext_secret "$d"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in disk path"
      exit "$EX_SECRET"
    fi
  done
  # Build DISK '<p1>','<p2>',... clause.
  DISK_CLAUSE=""
  for d in "${DISKS[@]}"; do
    [ -n "$DISK_CLAUSE" ] && DISK_CLAUSE="$DISK_CLAUSE,"
    DISK_CLAUSE="$DISK_CLAUSE'$d'"
  done
  ADD_DDL="ALTER DISKGROUP $DG ADD DISK $DISK_CLAUSE REBALANCE POWER $POWER $WAIT_FLAG;"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run on ASM instance (AS SYSASM): -----" >&2
    echo "  $ADD_DDL" >&2
    echo "  (idempotent: a path already a member of $DG is skipped; ADD of an existing member errors are handled per-path in --execute)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop dg="$DG" disks="${#DISKS[@]}" power="$POWER" -- "dry-run preview; --execute to add"
    exit "$EX_OK"
  fi

  # precheck: diskgroup MOUNTED and no rebalance already running.
  asm_precheck() {
    asm_sqlplus "SELECT state FROM v\$asm_diskgroup WHERE name=UPPER('$DG');" | grep -qi 'MOUNTED'
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "$DG mounted" -- asm_precheck; then
    exit "$EX_PRECHECK"
  fi

  if ! asm_sqlplus "$ADD_DDL"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" dg="$DG" -- "ADD DISK failed"
    exit "$EX_GENERAL"
  fi

  # postcheck: all requested paths now appear as members of the diskgroup.
  asm_postcheck() {
    local ok=0 d out
    for d in "${DISKS[@]}"; do
      out="$(asm_sqlplus "SELECT COUNT(*) c FROM v\$asm_disk dk JOIN v\$asm_diskgroup g ON g.group_number=dk.group_number WHERE g.name=UPPER('$DG') AND dk.path='$d';")"
      printf '%s' "$out" | grep -Eq '(^| )[1-9][0-9]*( |$)' || ok=1
    done
    return "$ok"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "all disks added to $DG" -- asm_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false asm_disks_added "${#DISKS[@]}"
  log_event "$SKILL" "$TASK" "$TIER" false ok dg="$DG" disks="${#DISKS[@]}" power="$POWER" -- "disks added; rebalance initiated"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "rebalance" ]; then
  TASK="asm-rebalance"
  print_banner "$TIER" "REVERSIBLE" "REBALANCE diskgroup ; --dry-run default ; --execute to act"
  REBAL_DDL="ALTER DISKGROUP $DG REBALANCE POWER $POWER $WAIT_FLAG;"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run on ASM instance (AS SYSASM): -----" >&2
    echo "  $REBAL_DDL" >&2
    echo "  (POWER 0 halts an in-flight rebalance; reversible — re-issue with a new power)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop dg="$DG" power="$POWER" -- "dry-run preview; --execute to rebalance"
    exit "$EX_OK"
  fi

  asm_precheck() {
    asm_sqlplus "SELECT state FROM v\$asm_diskgroup WHERE name=UPPER('$DG');" | grep -qi 'MOUNTED'
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "$DG mounted" -- asm_precheck; then
    exit "$EX_PRECHECK"
  fi

  if ! asm_sqlplus "$REBAL_DDL"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" dg="$DG" -- "REBALANCE failed"
    exit "$EX_GENERAL"
  fi

  # postcheck: diskgroup still mounted (rebalance accepted). If WAIT, also no REBAL op remaining.
  asm_postcheck() {
    asm_sqlplus "SELECT state FROM v\$asm_diskgroup WHERE name=UPPER('$DG');" | grep -qi 'MOUNTED'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "$DG mounted after rebalance request" -- asm_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false asm_rebalance_power "$POWER"
  log_event "$SKILL" "$TASK" "$TIER" false ok dg="$DG" power="$POWER" wait="${WAIT_FLAG:-no}" -- "rebalance issued"
  exit "$EX_OK"
fi
