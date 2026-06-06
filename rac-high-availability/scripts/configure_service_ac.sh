#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set-ac/set-taf=T2 (--dry-run default ; --execute to act)
#
# configure_service_ac.sh - Configure Application Continuity (AC) or Transparent
# Application Failover (TAF) attributes on an EXISTING clustered service via srvctl.
# Modifying these service attributes is REVERSIBLE (you can set them back) and low
# blast-radius (it does not drop the service or move data) -> T2 with dry-run default.
#
# CREATING the service, the FULL AC architecture rollout, draining sessions for a
# planned switch, and any failover drill are DEEP / T3 concerns -> see the runbook
# references/runbooks.md#app-continuity. This script only flips attributes on a
# service that already exists, and shows current state.
#
# Why a script and not SQLcl MCP: srvctl is a HOST-level GI tool (SQLcl MCP restrict
# 4 = no host commands). Mechanism "script". In-DB visibility is sql/services_taf_status.sql.
#
# Subcommands:
#   show   -d DB -s SERVICE                 (T1) print srvctl config + in-DB attrs. Read-only.
#   set-ac -d DB -s SERVICE                 (T2) set Application Continuity:
#            FAILOVERTYPE=TRANSACTION, COMMIT_OUTCOME=TRUE, FAILOVER_RESTORE=AUTO,
#            replay/ drain/ session-state timeouts (tunable). Idempotent.
#   set-taf -d DB -s SERVICE                (T2) set classic SELECT TAF:
#            FAILOVERTYPE=SELECT, FAILOVERMETHOD=BASIC, FAILOVERRETRY/DELAY. Idempotent.
#
# Tunables (env or flags): --replay-timeout (default 300), --drain-timeout (60),
#   --failover-retry (30), --failover-delay (10), --grid-home PATH.
#
# Secrets: none. srvctl uses OS auth. NEVER pass DB credentials.
# 19c & 23ai: srvctl attribute names align; 23ai keeps -failover_restore AUTO and
#   adds finer drain controls. Deltas tracked in version-notes.md.
#
# Usage:
#   configure_service_ac.sh show    -d ORCL -s OLTP_SVC
#   configure_service_ac.sh set-ac  -d ORCL -s OLTP_SVC [--replay-timeout 300] [--execute]
#   configure_service_ac.sh set-taf -d ORCL -s RPT_SVC  [--failover-retry 30] [--execute]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
GRID_HOME="${GRID_HOME:-${ORACLE_HOME:-}}"

DB=""
SVC=""
REPLAY_TIMEOUT="300"
DRAIN_TIMEOUT="60"
FAILOVER_RETRY="30"
FAILOVER_DELAY="10"

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  show|set-ac|set-taf) : ;;
  -h|--help|"") sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'
                [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected show|set-ac|set-taf)." >&2
     exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    -d|--db)             DB="${2:?}"; shift 2 ;;
    -s|--service)        SVC="${2:?}"; shift 2 ;;
    --replay-timeout)    REPLAY_TIMEOUT="${2:?}"; shift 2 ;;
    --drain-timeout)     DRAIN_TIMEOUT="${2:?}"; shift 2 ;;
    --failover-retry)    FAILOVER_RETRY="${2:?}"; shift 2 ;;
    --failover-delay)    FAILOVER_DELAY="${2:?}"; shift 2 ;;
    --grid-home)         GRID_HOME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; exit "$EX_USAGE" ;;
  esac
done

# Validate identifiers (no shell/injection chars; sane Oracle names).
validate_ids() {
  for v in "$DB:db" "$SVC:service"; do
    name="${v%%:*}"; label="${v##*:}"
    if [ -z "$name" ]; then
      echo "ERROR: -$( [ "$label" = db ] && echo d || echo s ) ($label) is required." >&2
      log_event "$SKILL" "svc-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing $label"
      exit "$EX_USAGE"
    fi
    if ! printf '%s' "$name" | grep -Eq '^[A-Za-z][A-Za-z0-9_.$-]{0,63}$'; then
      echo "ERROR: $label '$name' is not a valid identifier." >&2
      log_event "$SKILL" "svc-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid $label"
      exit "$EX_USAGE"
    fi
  done
}
for n in "$REPLAY_TIMEOUT" "$DRAIN_TIMEOUT" "$FAILOVER_RETRY" "$FAILOVER_DELAY"; do
  case "$n" in ''|*[!0-9]*) echo "ERROR: timeouts/retries must be integers." >&2; exit "$EX_USAGE" ;; esac
done

find_bin() {
  local name="$1"
  if [ -n "$GRID_HOME" ] && [ -x "$GRID_HOME/bin/$name" ]; then printf '%s' "$GRID_HOME/bin/$name"; return 0; fi
  command -v "$name" 2>/dev/null || return 1
}
SRVCTL="$(find_bin srvctl || true)"
if [ -z "$SRVCTL" ]; then
  echo "ERROR: srvctl not found (set --grid-home or ORACLE_HOME)." >&2
  log_event "$SKILL" "svc-$SUBCMD" T1 false fail code="$EX_PRECHECK" -- "srvctl not found"
  exit "$EX_PRECHECK"
fi

validate_ids

# ============================ SHOW (T1) ====================================
if [ "$SUBCMD" = "show" ]; then
  TIER="T1"; TASK="svc-show"
  print_banner "$TIER" "OBSERVE" "show service config + AC/TAF attributes (read-only)"
  echo "### srvctl config service -d $DB -s $SVC" >&2
  set +e
  "$SRVCTL" config service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" service="$SVC" srvctl_rc="$rc" -- "service config reported"
  echo "(For the in-DB view of all services, run sql/services_taf_status.sql via dba_ai_conn.)" >&2
  exit "$EX_OK"
fi

# ============================ SET-AC / SET-TAF (T2) ========================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

# Build the srvctl modify argument list for the chosen mode.
build_modify_args() {
  if [ "$SUBCMD" = "set-ac" ]; then
    # Application Continuity: replay full transactions on failover.
    printf '%s\n' \
      modify service -d "$DB" -s "$SVC" \
      -failovertype TRANSACTION \
      -commit_outcome TRUE \
      -failover_restore AUTO \
      -replay_init_time "$REPLAY_TIMEOUT" \
      -retention 86400 \
      -session_state DYNAMIC \
      -drain_timeout "$DRAIN_TIMEOUT" \
      -stopoption IMMEDIATE \
      -notification TRUE
  else
    # Classic SELECT TAF (re-runs the open query; no transactional replay).
    printf '%s\n' \
      modify service -d "$DB" -s "$SVC" \
      -failovertype SELECT \
      -failovermethod BASIC \
      -failoverretry "$FAILOVER_RETRY" \
      -failoverdelay "$FAILOVER_DELAY" \
      -notification TRUE
  fi
}

if [ "$SUBCMD" = "set-ac" ]; then TASK="svc-set-ac"; DESIRED="TRANSACTION"; else TASK="svc-set-taf"; DESIRED="SELECT"; fi
print_banner "$TIER" "REVERSIBLE" "set service failover attrs ($DESIRED) ; --dry-run default ; --execute to act"

# Idempotency guard: read current -failovertype; if already desired, no-op.
current_failovertype() {
  "$SRVCTL" config service -d "$DB" -s "$SVC" 2>/dev/null \
    | grep -iE 'failover type|Failover type' | head -1
}
already_set() { current_failovertype | grep -qi "$DESIRED"; }

# Map our srvctl args to a single printable/exec array.
mapfile -t MOD_ARGS < <(build_modify_args)

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: $SRVCTL ${MOD_ARGS[*]} -----" >&2
  if already_set; then
    echo "(idempotent: -failovertype is already $DESIRED; --execute would be a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" service="$SVC" desired="$DESIRED" -- "dry-run: already $DESIRED; no-op on execute"
  else
    log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" service="$SVC" desired="$DESIRED" -- "dry-run preview; --execute to apply $DESIRED failover attrs"
  fi
  exit "$EX_OK"
fi

# ---- execute path ----
if already_set; then
  log_event "$SKILL" "$TASK" "$TIER" false noop db="$DB" service="$SVC" desired="$DESIRED" -- "service already configured for $DESIRED failover; skipping"
  exit "$EX_OK"
fi

# Precheck: the service exists in the clusterware config.
svc_precheck() { "$SRVCTL" config service -d "$DB" -s "$SVC" >/dev/null 2>&1; }
if ! precheck "$SKILL" "$TASK" "$TIER" "service $SVC exists on db $DB" -- svc_precheck; then
  echo "HINT: create the service first (see runbook #app-continuity); this T2 helper only modifies an existing service." >&2
  exit "$EX_PRECHECK"
fi

set +e
"$SRVCTL" "${MOD_ARGS[@]}" 2>&1 | _odb_redact
rc=${PIPESTATUS[0]}
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" service="$SVC" -- "srvctl modify service exited $rc"
  exit "$EX_GENERAL"
fi

# Postcheck: the desired failovertype is now set.
if ! postcheck "$SKILL" "$TASK" "$TIER" "failovertype is $DESIRED" -- already_set; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false service_failover_configured 1
log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" service="$SVC" desired="$DESIRED" -- "service failover attributes applied; verify clients are FAN/ONS-aware (see runbook)"
echo "NOTE: AC/TAF only protects FAN/ONS-aware clients with a replay-capable driver." >&2
echo "      Confirm client side (UCP / JDBC replay / OCI) per runbook #app-continuity." >&2
exit "$EX_OK"
