#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# init/spfile parameter configuration for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through the SQLcl MCP-saved connection dba_ai_conn (wallet). mechanism: sqlcl-mcp.
#
# Subcommands:
#   show --name NAME[%]                 (T1) print running + spfile value(s). Read-only, runs now.
#   set  --name NAME --value VAL        (T2) ALTER SYSTEM SET. Idempotent (already-set -> no-op).
#        [--scope BOTH|SPFILE|MEMORY] [--quote] [--comment "ref"]
#
# Reversibility: 'set' prints the CURRENT value first (your rollback value) and writes a
#   COMMENT= tag into the spfile. To roll back, re-run 'set' with the old value, or
#   ALTER SYSTEM RESET <name> SCOPE=SPFILE (by hand) for params with no prior explicit value.
#   This script NEVER bounces the instance; static / SCOPE=SPFILE changes need a restart
#   (a T3 action -> see references/runbooks.md). The wrapper warns when a restart is implied.
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   spfile_parameter.sh show --name open_cursors
#   spfile_parameter.sh set  --name open_cursors --value 1000 --scope BOTH [--execute]
#   spfile_parameter.sh set  --name db_recovery_file_dest_size --value 50G --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

# Parameters that are STATIC (need a restart to take effect). Used only to warn the
# operator that SCOPE=SPFILE + instance bounce is required (bounce itself = T3 runbook).
STATIC_HINT="processes sga_max_size db_block_size db_files log_buffer audit_trail \
compatible db_recovery_file_dest enable_pluggable_database cluster_database \
use_large_pages memory_max_target"

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  show|set) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected show|set)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
P_NAME="" ; P_VALUE="" ; P_SCOPE="BOTH" ; P_QUOTE="N" ; P_COMMENT="oracle-dba provisioning"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)    P_NAME="${2:?}"; shift 2 ;;
    --value)   P_VALUE="${2:?}"; shift 2 ;;
    --scope)   P_SCOPE="${2:?}"; shift 2 ;;
    --quote)   P_QUOTE="Y"; shift ;;
    --comment) P_COMMENT="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate parameter name (defence in depth; SQL also re-checks).
validate_pname() {
  if [ -z "$P_NAME" ]; then
    echo "ERROR: --name is required." >&2
    log_event "$SKILL" "spfile-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$P_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#%]{0,127}$'; then
    echo "ERROR: --name '$P_NAME' is not a valid parameter name." >&2
    log_event "$SKILL" "spfile-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid parameter name"
    exit "$EX_USAGE"
  fi
}

# ============================ SHOW (T1) ====================================
if [ "$SUBCMD" = "show" ]; then
  TIER="T1"
  validate_pname
  print_banner "$TIER" "OBSERVE" "show parameter value (read-only)"
  if ! connect_db "$SKILL" "spfile-show" "DEFINE P_NAME=$P_NAME
@$SQL_DIR/spfile_parameter_show.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "spfile-show" "$TIER" false ok param="$P_NAME" -- "parameter shown"
  exit "$EX_OK"
fi

# ============================ SET (T2) =====================================
TIER="T2"
TASK="spfile-set"
require_dry_run "${ORIG_ARGS[@]}"
validate_pname
case "$P_SCOPE" in BOTH|SPFILE|MEMORY) : ;; *) echo "ERROR: --scope must be BOTH|SPFILE|MEMORY." >&2; exit "$EX_USAGE" ;; esac
if [ -z "$P_VALUE" ]; then
  echo "ERROR: --value is required for 'set'." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --value"
  exit "$EX_USAGE"
fi
# Reject plaintext-secret-looking values defensively.
case "$P_VALUE" in
  */*@*|*password=*|*PASSWORD=*) echo "ERROR: value looks like a credential; secrets come from the wallet." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext value rejected"; exit "$EX_SECRET" ;;
esac

print_banner "$TIER" "REVERSIBLE" "ALTER SYSTEM SET $P_NAME ; --dry-run default ; --execute to act"

# Warn if this looks like a static parameter (restart required to take effect).
LOWER_NAME="$(printf '%s' "$P_NAME" | tr 'A-Z' 'a-z')"
for s in $STATIC_HINT; do
  if [ "$LOWER_NAME" = "$s" ]; then
    echo "NOTE: '$P_NAME' is typically STATIC. Use --scope SPFILE; the new value takes effect" >&2
    echo "      only after an instance RESTART (a T3 action -> references/runbooks.md). This" >&2
    echo "      script does NOT bounce the instance." >&2
    break
  fi
done

if [ "$ODB_DRY_RUN" = true ]; then
  Q=""; [ "$P_QUOTE" = "Y" ] && Q="'"
  echo "----- [dry-run] would run: ALTER SYSTEM SET $P_NAME = ${Q}${P_VALUE}${Q} COMMENT='$P_COMMENT' SCOPE=$P_SCOPE -----" >&2
  echo "(current value will be printed as your rollback value when run with --execute)" >&2
  echo "(idempotent: if already at this value in scope $P_SCOPE, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop param="$P_NAME" scope="$P_SCOPE" -- "dry-run preview; --execute to set parameter"
  exit "$EX_OK"
fi

# Precheck: parameter exists (read-only). Routed through connect_db.
param_precheck() {
  connect_db "$SKILL" "$TASK" "SELECT name FROM v\$parameter WHERE name=LOWER('$P_NAME');" \
    | grep -qi "$LOWER_NAME"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "parameter $P_NAME exists" -- param_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE P_NAME=$P_NAME
DEFINE P_VALUE=$P_VALUE
DEFINE P_SCOPE=$P_SCOPE
DEFINE P_QUOTE=$P_QUOTE
DEFINE P_COMMENT=$P_COMMENT
@$SQL_DIR/spfile_parameter_set.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" param="$P_NAME" -- "set parameter failed"
  exit "$EX_GENERAL"
fi

# Postcheck: spfile (and/or memory) now reflects the value. For SCOPE=SPFILE on a
# static param the running value may differ until restart, so we check the spfile side.
param_postcheck() {
  if [ "$P_SCOPE" = "MEMORY" ]; then
    connect_db "$SKILL" "$TASK" "SELECT display_value FROM v\$parameter WHERE name=LOWER('$P_NAME');" \
      | grep -Fq "$P_VALUE"
  else
    connect_db "$SKILL" "$TASK" "SELECT display_value FROM v\$spparameter WHERE name=LOWER('$P_NAME');" \
      | grep -Fq "$P_VALUE"
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "parameter $P_NAME = $P_VALUE persisted" -- param_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok param="$P_NAME" scope="$P_SCOPE" -- "parameter set"
exit "$EX_OK"
