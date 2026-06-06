#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# lb_config.sh - Tune a service's connection / runtime load-balancing attributes
# (CLB_GOAL / GOAL[RLB] / FAN) on an EXISTING database service. This is the GATED
# T2 wrapper that fronts sql/service_set_lb_attrs.sql: it validates the requested
# attributes against an allow-list FIRST, previews by DEFAULT (--dry-run), and only
# invokes connect_db on the explicit --execute path. Sources oracle-dba-common
# helpers; never reinvents the dry-run / log / connect guards.
#
# Why a wrapper and not a bare SQL invocation: changing CLB_GOAL/GOAL/FAN MUTATES the
# service (DBMS_SERVICE.MODIFY_SERVICE), so it is a T2 action and MUST be --dry-run by
# default with an explicit --execute gate (conventions section 7). The bare SQL has no
# such gate; this wrapper supplies it and validates the substitution DEFINEs before
# they ever flow into the PL/SQL.
#
# Mechanism: in-DB tuning runs the SQL via SQLcl MCP saved connection dba_ai_conn.
# NOTE: for CLUSTER-MANAGED (srvctl-created) services on RAC the cluster (OCR) is the
# source of truth -> prefer `srvctl modify service -clbgoal/-rlbgoal/-notification`
# (see runbook #app-continuity / scripts/rac_service.sh). This SQL path is the
# single-instance / non-CRS fallback and the verification helper.
#
# Subcommands:
#   show   -s SERVICE                            (T1) read-only LB posture via sql/load_balancing_check.sql
#   set    -s SERVICE -clb LONG|SHORT \
#          -rlb NONE|SERVICE_TIME|THROUGHPUT \
#          -fan TRUE|FALSE                        (T2) set CLB/RLB/FAN ; idempotent (already-matching -> NOOP)
#
# Allow-lists (validated BEFORE any DB call):
#   SERVICE : valid Oracle identifier, AND confirmed present in DBA_SERVICES (set path)
#   CLB     : LONG | SHORT
#   RLB     : NONE | SERVICE_TIME | THROUGHPUT
#   FAN     : TRUE | FALSE
#
# Usage:
#   lb_config.sh show -s OLTP_SVC
#   lb_config.sh set  -s OLTP_SVC -clb LONG -rlb SERVICE_TIME -fan TRUE            # preview (default)
#   lb_config.sh set  -s OLTP_SVC -clb LONG -rlb SERVICE_TIME -fan TRUE --execute  # apply
#
# Secrets: none on argv. SQLcl connects via the wallet alias dba_ai_conn only.
# 19c & 23ai EE: DBMS_SERVICE attribute surface identical. Exit codes: see _common conventions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
LB_SQL="$SCRIPT_DIR/../sql/service_set_lb_attrs.sql"
CHECK_SQL="$SCRIPT_DIR/../sql/load_balancing_check.sql"

SVC=""
CLB=""
RLB=""
FAN=""

usage() {
  cat >&2 <<EOF
Usage: $0 <show|set> -s <service> [-clb LONG|SHORT] [-rlb NONE|SERVICE_TIME|THROUGHPUT] [-fan TRUE|FALSE] [--dry-run|--execute]
  show   -s <service>                          read-only LB posture (T1)
  set    -s <service> -clb .. -rlb .. -fan ..  tune CLB_GOAL/GOAL/FAN (T2; --dry-run default, --execute to act)
Allow-list: CLB in {LONG,SHORT}; RLB in {NONE,SERVICE_TIME,THROUGHPUT}; FAN in {TRUE,FALSE};
            SERVICE a valid identifier that must already exist in DBA_SERVICES.
NOTE: on CLUSTER-MANAGED services prefer 'srvctl modify service -clbgoal/-rlbgoal/-notification'
      (runbook #app-continuity); this SQL path is the single-instance / non-CRS fallback.
EOF
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  show|set) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected show|set)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    -s|--service) SVC="${2:?}"; shift 2 ;;
    -clb|--clb)   CLB="${2:?}"; shift 2 ;;
    -rlb|--rlb)   RLB="${2:?}"; shift 2 ;;
    -fan|--fan)   FAN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ----- validation helpers (allow-list FIRST, before any DB call) -----
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$'; }
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

if [ -z "$SVC" ] || ! valid_ident "$SVC"; then
  echo "ERROR: -s <service> required and must be a valid identifier." >&2
  log_event "$SKILL" "lb-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid -s"
  exit "$EX_USAGE"
fi

# ============================ SHOW (T1) ====================================
if [ "$SUBCMD" = "show" ]; then
  TIER="T1"; TASK="lb-show"
  print_banner "$TIER" "OBSERVE" "load-balancing posture for $SVC (read-only)"
  if ! connect_db "$SKILL" "$TASK" "@$CHECK_SQL"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" svc="$SVC" -- "load_balancing_check.sql connect failed"
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok svc="$SVC" -- "LB posture reported"
  exit "$EX_OK"
fi

# ============================ SET (T2) =====================================
TIER="T2"; TASK="lb-set"
require_dry_run "${ORIG_ARGS[@]}"

# Allow-list every mutating DEFINE BEFORE it can reach the PL/SQL bind.
CLB="$(upper "$CLB")"; RLB="$(upper "$RLB")"; FAN="$(upper "$FAN")"
case "$CLB" in LONG|SHORT) : ;; *) echo "ERROR: -clb must be LONG|SHORT (got '$CLB')." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" svc="$SVC" -- "invalid -clb"; exit "$EX_USAGE" ;; esac
case "$RLB" in NONE|SERVICE_TIME|THROUGHPUT) : ;; *) echo "ERROR: -rlb must be NONE|SERVICE_TIME|THROUGHPUT (got '$RLB')." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" svc="$SVC" -- "invalid -rlb"; exit "$EX_USAGE" ;; esac
case "$FAN" in TRUE|FALSE) : ;; *) echo "ERROR: -fan must be TRUE|FALSE (got '$FAN')." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" svc="$SVC" -- "invalid -fan"; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "set $SVC CLB=$CLB RLB=$RLB FAN=$FAN ; --dry-run default, --execute (undo: re-run with prior values)"

# Precheck: the service must already exist in DBA_SERVICES (we tune, we do not create).
# connect_db only surfaces SQLcl's exit code, so the SQL must EXIT non-zero when the
# service is absent (a SELECT that returns 0 rows still exits 0). Force an error.
svc_exists() {
  connect_db "$SKILL" "$TASK-precheck" "WHENEVER SQLERROR EXIT 3
BEGIN
  FOR r IN (SELECT 1 FROM dba_services WHERE UPPER(name)=UPPER('$SVC')) LOOP RETURN; END LOOP;
  RAISE_APPLICATION_ERROR(-20002, 'service not found');
END;
/"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "service $SVC exists in DBA_SERVICES" -- svc_exists; then
  echo "HINT: create/relocate the cluster-managed service via srvctl first (scripts/rac_service.sh); this tunes an existing service only." >&2
  exit "$EX_PRECHECK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would set service $SVC -> CLB_GOAL=$CLB GOAL=$RLB FAN=$FAN -----" >&2
  echo "(would run: DEFINE SVC=$SVC DEFINE CLB=$CLB DEFINE RLB=$RLB DEFINE FAN=$FAN @sql/service_set_lb_attrs.sql via dba_ai_conn)" >&2
  echo "(reversible: re-run with the prior CLB/RLB/FAN values; the SQL no-ops if already matching)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop svc="$SVC" clb="$CLB" rlb="$RLB" fan="$FAN" -- "dry-run preview; --execute to apply LB attrs"
  exit "$EX_OK"
fi

# ---- execute path: only here do we run the mutating SQL ----
DEFINES="DEFINE SVC=$SVC
DEFINE CLB=$CLB
DEFINE RLB=$RLB
DEFINE FAN=$FAN
@$LB_SQL"
if ! connect_db "$SKILL" "$TASK" "$DEFINES"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" svc="$SVC" -- "service_set_lb_attrs.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: confirm the service now reports the requested attributes. Must EXIT
# non-zero when the attributes did NOT take (0 rows otherwise exits 0 from SQLcl).
verify_lb() {
  connect_db "$SKILL" "$TASK-postcheck" "WHENEVER SQLERROR EXIT 7
BEGIN
  FOR r IN (SELECT 1 FROM dba_services WHERE UPPER(name)=UPPER('$SVC')
            AND clb_goal='$CLB' AND goal='$RLB' AND aq_ha_notifications='$FAN') LOOP RETURN; END LOOP;
  RAISE_APPLICATION_ERROR(-20003, 'LB attributes not applied');
END;
/"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "service $SVC has CLB=$CLB RLB=$RLB FAN=$FAN" -- verify_lb; then
  exit "$EX_POSTCHECK"
fi
emit_metric "$SKILL" "$TASK" "$TIER" false service_lb_configured 1
log_event "$SKILL" "$TASK" "$TIER" false ok svc="$SVC" clb="$CLB" rlb="$RLB" fan="$FAN" -- "LB attrs applied; undo by re-running with prior values"
exit "$EX_OK"
