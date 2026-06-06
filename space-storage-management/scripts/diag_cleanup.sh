#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | age-based ADRCI purge + adump (.aud) age-prune ; --dry-run default ; --execute
#
# diag_cleanup.sh - Reclaim space under the ADR (diagnostic_dest) and the OS audit file
# destination (audit_file_dest), age-based only. HOST operation: ADRCI and the .aud files live
# on the host; this wrapper runs the `adrci` binary and prunes old `.aud`/`.trc`/`.trm` files.
# It NEVER touches datafiles, redo, controlfiles, or backups — only trace/incident/cdump under
# ADR and the OS audit (.aud) files.
#
# WHAT IS T2 HERE (reversible-by-policy / age-bounded): trace, incident, and cdump files older
# than the retention age are diagnostic artifacts, not recovery data. Removing aged copies is the
# routine reclaim every ADR shortpurge/autopurge already performs; we make it explicit, gated,
# logged, and idempotent (a second run finds nothing newly aged -> noop).
#
# WHAT IS NOT DONE HERE: purging UNIFIED_AUDIT_TRAIL rows (that is DBMS_AUDIT_MGMT, out of scope),
# deleting the ALERT log (use log_rotate.sh), or any non-age-bounded blanket delete.
#
# Args:
#   --adr-home PATH        explicit ADR home to purge (else purge ALL homes ADRCI sees)
#   --age-days N           retention age in DAYS for ADR purge + adump prune (default 30; > 0)
#   --audit-dir PATH       OS audit_file_dest to age-prune (*.aud/*.trc/*.trm). If omitted, the
#                          adump prune step is SKIPPED (ADR purge still runs).
#   --execute | --dry-run
#
# Secrets: none used; ADRCI + filesystem only. No DB credentials. No plaintext.
# Stable across Oracle 19c & 23ai EE (ADR layout unchanged). Exit: 0 ok/noop, 2 usage, 4 connect, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="diag-cleanup"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

ODB_ADRCI_BIN="${ODB_ADRCI_BIN:-adrci}"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

ADR_HOME=""; AGE_DAYS="30"; AUDIT_DIR=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --adr-home)  ADR_HOME="${2:?--adr-home needs a value}"; shift 2 ;;
    --age-days)  AGE_DAYS="${2:?--age-days needs a value}"; shift 2 ;;
    --audit-dir) AUDIT_DIR="${2:?--audit-dir needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$AGE_DAYS" in ''|*[!0-9]*) echo "ERROR: --age-days must be a positive integer." >&2; exit "$EX_USAGE" ;; esac
if [ "$AGE_DAYS" -lt 1 ]; then echo "ERROR: --age-days must be >= 1." >&2; exit "$EX_USAGE"; fi
# Reject anything credential-like in free-text paths.
if ! _odb_assert_no_plaintext_secret "$ADR_HOME" "$AUDIT_DIR"; then
  log_event "$SKILL" "$TASK" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext secret in path arg"; exit "$EX_SECRET"
fi
AGE_MIN=$(( AGE_DAYS * 24 * 60 ))

TIER="T2"
print_banner "$TIER" "REVERSIBLE" "ADRCI purge + adump age-prune (age=${AGE_DAYS}d) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Build the ADRCI command set. `purge -age <min> -type ...` is age-bounded and idempotent.
adrci_cmds() {
  local body=""
  [ -n "$ADR_HOME" ] && body="SET HOMEPATH $ADR_HOME"$'\n'
  body="${body}purge -age $AGE_MIN -type ALERT
purge -age $AGE_MIN -type TRACE
purge -age $AGE_MIN -type INCIDENT
purge -age $AGE_MIN -type CDUMP
purge -age $AGE_MIN -type HM"
  printf '%s\n' "$body"
}

run_adrci() {
  local body="$1" rc
  if ! command -v "$ODB_ADRCI_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" T1 false fail code="$EX_CONNECT" -- "adrci '$ODB_ADRCI_BIN' not found"
    return "$EX_CONNECT"
  fi
  set +e
  printf '%s\nEXIT\n' "$body" | "$ODB_ADRCI_BIN" 2>&1 | _odb_redact
  rc=${PIPESTATUS[1]}
  set -e
  return "$rc"
}

# adump prune candidate count (age-based; .aud/.trc/.trm only). Never deletes datafiles/redo.
audit_candidates() {
  [ -n "$AUDIT_DIR" ] && [ -d "$AUDIT_DIR" ] || { echo 0; return 0; }
  find "$AUDIT_DIR" -maxdepth 1 -type f \( -name '*.aud' -o -name '*.trc' -o -name '*.trm' \) -mtime +"$AGE_DAYS" 2>/dev/null | wc -l | tr -d ' '
}

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run ADRCI (age=${AGE_DAYS}d / ${AGE_MIN}min): -----" >&2
  adrci_cmds | sed 's/^/  /' >&2
  if [ -n "$AUDIT_DIR" ]; then
    cand="$(audit_candidates)"
    echo "  would prune $cand aged *.aud/*.trc/*.trm file(s) under $AUDIT_DIR (older than ${AGE_DAYS}d)" >&2
  else
    echo "  (no --audit-dir given; adump prune step skipped)" >&2
  fi
  echo "  (Nothing deleted. Pass --execute to act.)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop age_days="$AGE_DAYS" -- "dry-run preview; --execute to purge"
  exit "$EX_OK"
fi

# ---- act: ADR purge ----
log_event "$SKILL" "$TASK" "$TIER" false ok age_days="$AGE_DAYS" -- "running ADRCI age purge"
if ! run_adrci "$(adrci_cmds)"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "ADRCI purge failed"
  exit "$EX_GENERAL"
fi

# ---- act: adump age-prune (optional) ----
pruned=0
if [ -n "$AUDIT_DIR" ]; then
  if [ ! -d "$AUDIT_DIR" ]; then
    echo "WARN: --audit-dir '$AUDIT_DIR' not a directory; skipping adump prune." >&2
  else
    pruned="$(audit_candidates)"
    # -mtime +N: strictly older than N days; only .aud/.trc/.trm; maxdepth 1 = no recursion.
    find "$AUDIT_DIR" -maxdepth 1 -type f \( -name '*.aud' -o -name '*.trc' -o -name '*.trm' \) -mtime +"$AGE_DAYS" -delete 2>/dev/null || true
  fi
fi

# ---- postcheck: no aged adump candidates remain (idempotent target reached) ----
post_check() { [ "$(audit_candidates)" = "0" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "no aged adump files remain under audit-dir" -- post_check; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false diag_adump_pruned "$pruned"
log_event "$SKILL" "$TASK" "$TIER" false ok age_days="$AGE_DAYS" adump_pruned="$pruned" -- "diag cleanup complete (ADR purge + adump prune)"
exit "$EX_OK"
