#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | create/alter a PDB lockdown profile and assign it to a PDB ; --dry-run default ; --execute to act
#
# Lockdown profile configuration (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB DDL (CREATE/ALTER LOCKDOWN PROFILE; ALTER SYSTEM SET PDB_LOCKDOWN inside a PDB)
# runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# A lockdown profile is a CDB-level object (managed from CDB$ROOT) that DISABLEs
# features/options/statements; it takes effect inside a PDB only once that PDB's
# PDB_LOCKDOWN parameter is set to the profile name.
#
# Sub-actions:
#   --action apply      : create profile if absent + add DISABLE FEATURE rules (idempotent).
#   --action drop-rule  : remove named rules from the profile (idempotent).
#   --action assign     : set PDB_LOCKDOWN=<profile> inside --pdb (idempotent). Use
#                         --profile NONE to clear the assignment.
# Run apply/drop-rule from CDB$ROOT (verified). assign switches into --pdb internally.
#
# Reversible: drop-rule / re-apply restore rules; assign NONE clears. Dropping the whole
# profile (DROP LOCKDOWN PROFILE) is more disruptive -> references/runbooks.md#lockdown-drop.
#
# Usage:
#   lockdown_profile.sh --action apply     --profile ODB_PDB_LOCKDOWN --rules "ALTER_SYSTEM,OS_ACCESS,NETWORK_ACCESS" [--execute]
#   lockdown_profile.sh --action drop-rule --profile ODB_PDB_LOCKDOWN --rules "NETWORK_ACCESS" [--execute]
#   lockdown_profile.sh --action assign    --profile ODB_PDB_LOCKDOWN --pdb SALES [--execute]
#   lockdown_profile.sh --action assign    --profile NONE             --pdb SALES [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; }

ACTION=""; PROFILE=""; RULES=""; PDB_NAME=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)  ACTION="$(printf '%s' "${2:?}" | tr '[:upper:]' '[:lower:]')"; shift 2 ;;
    --profile) PROFILE="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --rules)   RULES="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --pdb)     PDB_NAME="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

case "$ACTION" in
  apply|drop-rule|assign) : ;;
  *) echo "ERROR: --action must be apply|drop-rule|assign" >&2
     log_event "$SKILL" "lockdown" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --action"
     usage; exit "$EX_USAGE" ;;
esac

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

root_precheck() {
  connect_db "$SKILL" "lockdown" \
    "SELECT SYS_CONTEXT('USERENV','CON_NAME') FROM dual;" | grep -q 'CDB\$ROOT'
}

# ---------------- assign ----------------
if [ "$ACTION" = "assign" ]; then
  TASK="lockdown-assign"
  if [ -z "$PROFILE" ] || [ -z "$PDB_NAME" ]; then
    echo "ERROR: --profile and --pdb are required for assign." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --profile/--pdb"
    usage; exit "$EX_USAGE"
  fi
  if ! valid_ident "$PDB_NAME"; then echo "ERROR: --pdb '$PDB_NAME' invalid." >&2; exit "$EX_USAGE"; fi
  if [ "$PROFILE" != "NONE" ] && ! valid_ident "$PROFILE"; then echo "ERROR: --profile '$PROFILE' invalid." >&2; exit "$EX_USAGE"; fi

  print_banner "$TIER" "REVERSIBLE" "assign lockdown $PROFILE to PDB $PDB_NAME ; --dry-run default ; --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run (in PDB $PDB_NAME): ALTER SYSTEM SET PDB_LOCKDOWN='$([ "$PROFILE" = NONE ] && echo '' || echo "$PROFILE")' SCOPE=BOTH -----" >&2
    echo "(idempotent: if already set to the target, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop pdb="$PDB_NAME" profile="$PROFILE" -- "dry-run preview; --execute to act"
    exit "$EX_OK"
  fi

  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi

  if ! connect_db "$SKILL" "$TASK" "DEFINE PDB_NAME=$PDB_NAME
DEFINE PROFILE=$PROFILE
@$SQL_DIR/lockdown_assign.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" pdb="$PDB_NAME" -- "assign failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: PDB_LOCKDOWN inside the PDB equals the target (or empty for NONE).
  pc() {
    local want; want="$([ "$PROFILE" = NONE ] && echo '' || echo "$PROFILE")"
    local out
    out="$(connect_db "$SKILL" "$TASK" \
      "ALTER SESSION SET CONTAINER=\"$PDB_NAME\";
SELECT NVL(value,'EMPTY') FROM v\$parameter WHERE name='pdb_lockdown';")"
    if [ -z "$want" ]; then printf '%s\n' "$out" | grep -q 'EMPTY'; else printf '%s\n' "$out" | grep -qi "$want"; fi
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "PDB_LOCKDOWN set in $PDB_NAME" -- pc; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok pdb="$PDB_NAME" profile="$PROFILE" -- "lockdown assignment ensured"
  exit "$EX_OK"
fi

# ---------------- apply / drop-rule ----------------
TASK="lockdown-$ACTION"
if [ -z "$PROFILE" ] || [ -z "$RULES" ]; then
  echo "ERROR: --profile and --rules are required for $ACTION." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --profile/--rules"
  usage; exit "$EX_USAGE"
fi
if ! valid_ident "$PROFILE"; then echo "ERROR: --profile '$PROFILE' invalid." >&2; exit "$EX_USAGE"; fi
# rules: comma list of feature identifiers
if ! printf '%s' "$RULES" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(,[A-Za-z][A-Za-z0-9_]*)*$'; then
  echo "ERROR: --rules must be FEATURE[,FEATURE...] (identifiers only)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --rules format"
  exit "$EX_USAGE"
fi

LD_ACTION="$([ "$ACTION" = apply ] && echo APPLY || echo DROP_RULE)"
print_banner "$TIER" "REVERSIBLE" "$ACTION lockdown $PROFILE rules=$RULES ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $LD_ACTION FEATURE rules ($RULES) on lockdown profile $PROFILE (from CDB\$ROOT) -----" >&2
  echo "(idempotent: existing rule on apply / absent rule on drop-rule -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop profile="$PROFILE" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "connected to CDB\$ROOT" -- root_precheck; then
  echo "ERROR: lockdown profiles are managed from CDB\$ROOT." >&2
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE PROFILE=$PROFILE
DEFINE RULES=$RULES
DEFINE LD_ACTION=$LD_ACTION
@$SQL_DIR/lockdown_profile.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" profile="$PROFILE" -- "$ACTION failed"
  exit "$EX_GENERAL"
fi

# Postcheck: profile exists (apply) — at least the profile row is present.
pc_prof() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_lockdown_profiles WHERE lockdown_profile_name=UPPER('$PROFILE');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if [ "$ACTION" = "apply" ]; then
  if ! postcheck "$SKILL" "$TASK" "$TIER" "lockdown profile $PROFILE present" -- pc_prof; then
    exit "$EX_POSTCHECK"
  fi
fi

log_event "$SKILL" "$TASK" "$TIER" false ok profile="$PROFILE" -- "lockdown profile rules ensured ($ACTION)"
exit "$EX_OK"
