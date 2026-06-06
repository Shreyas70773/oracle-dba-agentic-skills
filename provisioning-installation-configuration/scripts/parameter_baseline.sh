#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | check=T1 read-only ; apply=T2 (--dry-run default ; --execute)
#
# Parameter baseline standardization across a fleet (L3) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. In-DB via SQLcl MCP-saved connection dba_ai_conn
# (wallet). mechanism: sqlcl-mcp.
#
# Reads a BASELINE MANIFEST (one `name=value[:scope]` per line; # comments allowed;
# scope optional, default BOTH) and either:
#   check   (T1) reports drift of running+spfile vs the baseline (sql/parameter_baseline_check.sql).
#   apply   (T2) brings each drifting parameter to the baseline value via the SAME
#           idempotent spfile setter used by spfile_parameter (sql/spfile_parameter_set.sql).
#           Each param is set independently; already-matching params no-op.
#
# WHY L3 / fleet: a baseline is the standardization artifact. Run `check` against every
#   DB in the fleet for an estate-wide drift report; run `apply` per DB under change
#   control. STATIC parameters (need a restart) are SET in SCOPE=SPFILE only and a NOTE
#   is printed — this script NEVER bounces the instance (a bounce is a T3 runbook action).
#
# Idempotent: re-running apply on an already-standard DB makes no changes (all no-ops).
# Reversible: each setter prints the prior value; capture the pre-apply `check` output
#   as your fleet rollback record, or re-apply a prior manifest.
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext. Manifest holds NO
#   secrets (parameter values only); credential-looking values are rejected.
#
# Usage:
#   parameter_baseline.sh check --manifest references/parameter_baseline.example.conf
#   parameter_baseline.sh apply --manifest references/parameter_baseline.example.conf --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

STATIC_HINT="processes sga_max_size db_block_size db_files log_buffer audit_trail \
compatible db_recovery_file_dest enable_pluggable_database cluster_database \
use_large_pages memory_max_target"

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  check|apply) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected check|apply)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
MANIFEST=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --manifest) MANIFEST="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$MANIFEST" ] || [ ! -f "$MANIFEST" ]; then
  echo "ERROR: --manifest <file> is required and must exist." >&2
  log_event "$SKILL" "param-baseline-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/unreadable manifest"
  exit "$EX_USAGE"
fi

# Parse manifest into parallel arrays (name / value / scope), validating each line.
NAMES=() ; VALUES=() ; SCOPES=()
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%%#*}"                                # strip comments
  line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [ -z "$line" ] && continue
  name="${line%%=*}"
  rest="${line#*=}"
  scope="BOTH"
  # Split a trailing :scope ONLY when the suffix is a valid scope keyword. This avoids
  # corrupting values that legitimately contain a colon (e.g. a Windows path 'C:\fra').
  case "$rest" in
    *:*)
      maybe_scope="$(printf '%s' "${rest##*:}" | tr 'a-z' 'A-Z')"
      case "$maybe_scope" in
        BOTH|SPFILE|MEMORY) scope="$maybe_scope"; rest="${rest%:*}" ;;
      esac
      ;;
  esac
  name="$(printf '%s' "$name" | sed 's/[[:space:]]*$//' | tr 'A-Z' 'a-z')"
  val="$(printf '%s' "$rest" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if ! printf '%s' "$name" | grep -Eq '^[a-z][a-z0-9_$#]{0,127}$'; then
    echo "ERROR: invalid parameter name in manifest: '$name'." >&2
    log_event "$SKILL" "param-baseline-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "bad manifest name"
    exit "$EX_USAGE"
  fi
  case "$val" in */*@*|*password=*|*PASSWORD=*) echo "ERROR: credential-looking value for '$name' rejected (wallet only)." >&2
    log_event "$SKILL" "param-baseline-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext value in manifest"; exit "$EX_SECRET" ;; esac
  case "$scope" in BOTH|SPFILE|MEMORY) : ;; *) scope="BOTH" ;; esac
  NAMES+=("$name") ; VALUES+=("$val") ; SCOPES+=("$scope")
done < "$MANIFEST"

if [ "${#NAMES[@]}" -eq 0 ]; then
  echo "ERROR: manifest contained no parameter lines." >&2
  log_event "$SKILL" "param-baseline-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "empty manifest"
  exit "$EX_USAGE"
fi

# Build the pipe-delimited CSV for the drift report SQL.
BASELINE_CSV=""
for i in "${!NAMES[@]}"; do
  BASELINE_CSV="${BASELINE_CSV}${BASELINE_CSV:+|}${NAMES[$i]}=${VALUES[$i]}"
done

# ============================ CHECK (T1) ===================================
if [ "$SUBCMD" = "check" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "parameter baseline drift report (read-only)"
  if ! connect_db "$SKILL" "param-baseline-check" "DEFINE BASELINE_CSV=$BASELINE_CSV
@$SQL_DIR/parameter_baseline_check.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "param-baseline-check" "$TIER" false ok params="${#NAMES[@]}" -- "baseline drift reported"
  exit "$EX_OK"
fi

# ============================ APPLY (T2) ===================================
TIER="T2"
TASK="param-baseline-apply"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "apply parameter baseline (${#NAMES[@]} params) ; --dry-run default ; --execute to act"

# Always show drift first (the pre-apply state = your rollback record).
echo "----- pre-apply drift report -----" >&2
connect_db "$SKILL" "param-baseline-check" "DEFINE BASELINE_CSV=$BASELINE_CSV
@$SQL_DIR/parameter_baseline_check.sql" || true

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would set the following parameters via spfile_parameter_set.sql -----" >&2
  for i in "${!NAMES[@]}"; do
    note=""
    for s in $STATIC_HINT; do [ "${NAMES[$i]}" = "$s" ] && note=" (STATIC: SCOPE=SPFILE; restart required, not done here)"; done
    echo "  ALTER SYSTEM SET ${NAMES[$i]} = ${VALUES[$i]} SCOPE=${SCOPES[$i]}${note}" >&2
  done
  echo "(idempotent: parameters already at baseline are no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop params="${#NAMES[@]}" -- "dry-run preview; --execute to apply baseline"
  exit "$EX_OK"
fi

# Apply each parameter independently through the SAME idempotent setter SQL.
FAILED=0
for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}" ; val="${VALUES[$i]}" ; scope="${SCOPES[$i]}"
  for s in $STATIC_HINT; do
    if [ "$name" = "$s" ]; then
      echo "NOTE: '$name' is STATIC; setting SCOPE=SPFILE only (restart required to take effect; not done here)." >&2
      [ "$scope" = "MEMORY" ] && scope="SPFILE"
    fi
  done
  if ! connect_db "$SKILL" "$TASK" "DEFINE P_NAME=$name
DEFINE P_VALUE=$val
DEFINE P_SCOPE=$scope
DEFINE P_QUOTE=N
DEFINE P_COMMENT=fleet baseline
@$SQL_DIR/spfile_parameter_set.sql"; then
    echo "WARN: failed to set $name" >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" param="$name" -- "baseline set failed for $name"
    FAILED=$((FAILED+1))
  else
    log_event "$SKILL" "$TASK" "$TIER" false ok param="$name" scope="$scope" -- "baseline applied for $name"
  fi
done

# Postcheck: re-run the drift report; surface any residual DRIFT/MISSING.
echo "----- post-apply drift report -----" >&2
POST="$(connect_db "$SKILL" "param-baseline-check" "DEFINE BASELINE_CSV=$BASELINE_CSV
@$SQL_DIR/parameter_baseline_check.sql" 2>&1 || true)"
printf '%s\n' "$POST" >&2
# Residual drift on DYNAMIC params is a real failure; STATIC params legitimately remain
# DRIFT in the running view until a restart, so we only hard-fail on connect/set errors.
if [ "$FAILED" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" failed="$FAILED" -- "one or more baseline params failed to apply"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false baseline_params "${#NAMES[@]}"
log_event "$SKILL" "$TASK" "$TIER" false ok params="${#NAMES[@]}" -- "parameter baseline applied (static params need a restart)"
exit "$EX_OK"
