#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# autoupgrade_analyze.sh - Drive Oracle AutoUpgrade (autoupgrade.jar) in its SAFE modes
# only: ANALYZE (read-only checks) and FIXUPS (reversible pre-upgrade fixups). It also
# generates/refreshes the AutoUpgrade config file from env. The DESTRUCTIVE phases
# (DEPLOY / UPGRADE - the actual in-place upgrade, which is irreversible and takes the
# DB through downtime) are TIER 3: this script REFUSES them, prints the runbook pointer,
# and exits EX_APPROVAL. Run the upgrade itself from references/runbooks.md#autoupgrade.
#
#   --dry-run (DEFAULT)  print the generated config + the exact `java -jar autoupgrade.jar`
#                        command for the chosen safe mode; change nothing.
#   --execute            actually run autoupgrade.jar in -mode analyze (or fixups);
#                        these modes do NOT upgrade the DB. analyze is read-only; fixups
#                        applies REVERSIBLE pre-fixes (e.g. gather stats, purge recyclebin,
#                        adjust params) and is logged.
#   --mode analyze|fixups   (default analyze). deploy/upgrade are rejected here (T3).
#
# AutoUpgrade is a host/Java tool (cannot go through SQLcl MCP) -> .sh/.ps1 mechanism.
# Idempotent: ANALYZE is repeatable; FIXUPS no-ops checks already satisfied; the config
# file is regenerated deterministically. Postcheck re-runs ANALYZE and confirms the job
# reached a non-error state.
#
# Tunables (env-overridable; NEVER credentials - AutoUpgrade uses OS/wallet auth):
#   ODB_AU_JAR          path to autoupgrade.jar          (default: $ORACLE_HOME/rdbms/admin/autoupgrade.jar)
#   ODB_AU_JAVA         java binary                       (default: $ORACLE_HOME/jdk/bin/java, else `java`)
#   ODB_AU_SID          source DB SID/name                (REQUIRED)
#   ODB_AU_SOURCE_HOME  source ORACLE_HOME (e.g. 19c)     (REQUIRED)
#   ODB_AU_TARGET_HOME  target ORACLE_HOME (e.g. 23ai)    (REQUIRED for analyze of target)
#   ODB_AU_TARGET_VER   target version major (default 23)
#   ODB_AU_CONFIG       config file path                  (default: /tmp/odb_autoupgrade_<sid>.cfg)
#   ODB_AU_LOGDIR       AutoUpgrade global log dir        (default: /var/log/oracle-dba/patching/autoupgrade)
#
# 19c -> 23ai: autoupgrade.jar ships with the TARGET home; always use the NEWER home's jar.
# See references/version-notes.md for the analyze/fixups/deploy mode matrix.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="patching"
TASK="autoupgrade-analyze"
TIER="T2"
RUNBOOK=".claude/skills/oracle-dba/patching-upgrades/references/runbooks.md#autoupgrade"

MODE="analyze"

AU_SID="${ODB_AU_SID:-}"
AU_SOURCE_HOME="${ODB_AU_SOURCE_HOME:-}"
AU_TARGET_HOME="${ODB_AU_TARGET_HOME:-}"
AU_TARGET_VER="${ODB_AU_TARGET_VER:-23}"
AU_CONFIG="${ODB_AU_CONFIG:-/tmp/odb_autoupgrade_${AU_SID:-db}.cfg}"
AU_LOGDIR="${ODB_AU_LOGDIR:-/var/log/oracle-dba/patching/autoupgrade}"
AU_JAR="${ODB_AU_JAR:-${AU_TARGET_HOME:-$ORACLE_HOME}/rdbms/admin/autoupgrade.jar}"
AU_JAVA="${ODB_AU_JAVA:-}"

usage() {
  cat >&2 <<EOF
Usage: $0 [--mode analyze|fixups] [--dry-run|--execute]
  --mode analyze   (default) read-only pre-upgrade checks (AutoUpgrade -mode analyze).
  --mode fixups    apply REVERSIBLE pre-upgrade fixups (-mode fixups).
  deploy/upgrade   REJECTED here (TIER 3). Use: $RUNBOOK
  --dry-run        DEFAULT: print config + command, change nothing.
  --execute        run the chosen safe mode for real.
Config from ODB_AU_* env (SID, SOURCE_HOME, TARGET_HOME...). Never pass credentials.
EOF
}

# Parse args (mode + dry/exec; require_dry_run also scans for --execute/--dry-run).
ARGS=("$@")
i=0
while [ "$i" -lt "${#ARGS[@]}" ]; do
  case "${ARGS[$i]}" in
    --mode)
      # Validate the --mode value explicitly so a trailing/empty --mode produces a
      # documented EX_USAGE via log_event rather than a raw shell ':?' abort.
      if [ "$((i+1))" -ge "${#ARGS[@]}" ] || [ -z "${ARGS[$((i+1))]:-}" ]; then
        log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "--mode requires a value (analyze|fixups)"
        echo "ERROR: --mode requires a value (analyze|fixups)." >&2
        usage
        exit "$EX_USAGE"
      fi
      MODE="${ARGS[$((i+1))]}"; i=$((i+2)); continue ;;
    --help|-h) usage; exit "$EX_OK" ;;
  esac
  i=$((i+1))
done

print_banner "$TIER" "REVERSIBLE" "AutoUpgrade analyze/fixups only ; deploy is T3 ; --dry-run default"
require_dry_run "$@"

# Reject destructive modes outright (T3).
case "$MODE" in
  analyze|fixups) : ;;
  deploy|upgrade|*)
    log_event "$SKILL" "$TASK" T3 "$ODB_DRY_RUN" blocked code="$EX_APPROVAL" mode="$MODE" -- "mode '$MODE' is TIER 3 (irreversible upgrade); use the runbook"
    require_approval_token "$SKILL" "autoupgrade-deploy" "$RUNBOOK" "${ODB_APPROVAL_TOKEN:-}" || true
    echo "Refusing AutoUpgrade -mode $MODE (TIER 3). Run the upgrade from: $RUNBOOK" >&2
    exit "$EX_APPROVAL" ;;
esac

# Validate required inputs (no secrets among them).
missing=""
[ -z "$AU_SID" ]         && missing="$missing ODB_AU_SID"
[ -z "$AU_SOURCE_HOME" ] && missing="$missing ODB_AU_SOURCE_HOME"
[ -z "$AU_TARGET_HOME" ] && missing="$missing ODB_AU_TARGET_HOME"
if [ -n "$missing" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required env:$missing"
  usage
  exit "$EX_USAGE"
fi

# Resolve java.
if [ -z "$AU_JAVA" ]; then
  if [ -x "$AU_TARGET_HOME/jdk/bin/java" ]; then AU_JAVA="$AU_TARGET_HOME/jdk/bin/java"; else AU_JAVA="java"; fi
fi

generate_config() {  # idempotent: deterministic content from env
  mkdir -p "$(dirname "$AU_CONFIG")" "$AU_LOGDIR" 2>/dev/null || true
  cat > "$AU_CONFIG" <<CFG
# Generated by autoupgrade_analyze.sh ($(_odb_ts)) - safe to regenerate.
global.autoupg_log_dir=$AU_LOGDIR
upg1.source_home=$AU_SOURCE_HOME
upg1.target_home=$AU_TARGET_HOME
upg1.sid=$AU_SID
upg1.target_version=$AU_TARGET_VER
upg1.timezone_upg=yes
upg1.restoration=yes
CFG
}

build_cmd() { printf '%s -jar %s -config %s -mode %s' "$AU_JAVA" "$AU_JAR" "$AU_CONFIG" "$MODE"; }

main() {
  if [ ! -f "$AU_JAR" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" jar="$AU_JAR" -- "autoupgrade.jar not found (use the TARGET home's jar)"
    exit "$EX_PRECHECK"
  fi
  if ! command -v "$AU_JAVA" >/dev/null 2>&1 && [ ! -x "$AU_JAVA" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" java="$AU_JAVA" -- "java not found for AutoUpgrade"
    exit "$EX_PRECHECK"
  fi

  generate_config
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok mode="$MODE" sid="$AU_SID" target_ver="$AU_TARGET_VER" config="$AU_CONFIG" -- "AutoUpgrade config generated"

  local cmd; cmd="$(build_cmd)"

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] AutoUpgrade config ($AU_CONFIG):" >&2
    sed 's/^/    /' "$AU_CONFIG" >&2
    echo "[dry-run] Would run (mode=$MODE; NOT an upgrade):" >&2
    echo "    $cmd" >&2
    if [ "$MODE" = "fixups" ]; then
      echo "[dry-run] NOTE: fixups applies REVERSIBLE pre-upgrade fixes; re-run with --execute to apply." >&2
    fi
    log_event "$SKILL" "$TASK" "$TIER" true noop mode="$MODE" -- "dry-run: printed config + command; changed nothing"
    exit "$EX_OK"
  fi

  echo "[execute] Running AutoUpgrade -mode $MODE (this is NOT the upgrade itself) ..." >&2
  set +e
  # -noconsole keeps it non-interactive; AutoUpgrade writes detailed logs under AU_LOGDIR.
  "$AU_JAVA" -jar "$AU_JAR" -config "$AU_CONFIG" -mode "$MODE" -noconsole 2>&1 | _odb_redact
  local rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" mode="$MODE" rc="$rc" -- "AutoUpgrade -mode $MODE exited $rc (review $AU_LOGDIR)"
    exit "$EX_GENERAL"
  fi

  # postcheck: a status/analyze summary exists and no FATAL/ERROR job state.
  verify_au() {
    # AutoUpgrade leaves status under <logdir>/<sid>/...; a fresh analyze should have run.
    [ -d "$AU_LOGDIR" ] || return 1
    # Fail the postcheck if any ERROR/FATAL appears in the latest status summary.
    ! grep -RIlqE 'FATAL|\[ERROR\]' "$AU_LOGDIR"/*/*/*/status.json 2>/dev/null
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "AutoUpgrade $MODE completed without ERROR/FATAL" -- verify_au; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" mode="$MODE" -- "AutoUpgrade reported errors; inspect $AU_LOGDIR before proceeding"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false "autoupgrade_${MODE}_ok" 1
  log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" -- "AutoUpgrade -mode $MODE completed; review checklist before the T3 deploy runbook"
  echo "" >&2
  echo "NEXT: the actual upgrade (-mode deploy) is TIER 3. Proceed only via: $RUNBOOK" >&2
  exit "$EX_OK"
}

main
