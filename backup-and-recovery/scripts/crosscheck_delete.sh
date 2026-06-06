#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | crosscheck + DELETE OBSOLETE/EXPIRED within retention ; --dry-run preview (default) ; --execute to act
#
# Crosscheck & delete obsolete/expired (L2). Reconciles the RMAN repository with
# what is physically on disk/tape (CROSSCHECK), then DELETEs only:
#   - OBSOLETE backups (beyond the CONFIGURED retention policy), and/or
#   - EXPIRED backups (repository records whose physical file is gone).
# This is reversible/low-blast-radius because DELETE OBSOLETE only removes backups
# the retention policy already deems unnecessary, and DELETE EXPIRED only removes
# dangling catalog records (the files are already missing).
#
# HARD SAFETY RULES (enforced):
#   * --dry-run is the DEFAULT. With no flags it runs CROSSCHECK + LIST only and
#     PREVIEWS what DELETE would remove (REPORT OBSOLETE) — it deletes NOTHING.
#   * Deletion happens ONLY with --execute, and is always 'DELETE NOPROMPT'
#     (never interactive), scoped to OBSOLETE/EXPIRED WITHIN the configured policy.
#   * DELETE FORCE is NEVER issued by this script. Forcing deletion is a T3 action
#     and must go through the runbook (references/runbooks.md#delete-force) with an
#     approval token. --force here is REFUSED and points you at that runbook.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent: if there is nothing OBSOLETE/EXPIRED, it logs outcome=noop and exits 0.
#
# Usage:
#   crosscheck_delete.sh [--scope obsolete|expired|both] [--device disk|sbt|all]
#                        [--redundancy N | --recovery-window-days N]
#                        [--execute] [--dry-run] [--help]
#   (--force is intentionally refused; see runbook.)
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard,
#             6 approval (if --force attempted), 7 postcheck, 8 secret.

set -euo pipefail

SKILL="backup"
TASK="crosscheck-prune-l2"
TIER="T2"
RUNBOOK="references/runbooks.md#delete-force"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

SCOPE="both"
DEVICE="all"
REDUNDANCY=""
WINDOW_DAYS=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--scope obsolete|expired|both] [--device disk|sbt|all]
                        [--redundancy N | --recovery-window-days N] [--execute] [--dry-run]
  --scope S                obsolete | expired | both (default both).
  --device D               disk | sbt | all (default all). 'all' crosschecks every allocated type.
  --redundancy N           Override REPORT/DELETE OBSOLETE to REDUNDANCY N (else uses CONFIGURED policy).
  --recovery-window-days N Override to RECOVERY WINDOW OF N DAYS (else uses CONFIGURED policy).
  --execute                Perform the crosscheck + DELETE NOPROMPT (default: preview only).
  --dry-run                Force preview mode (default).
SAFETY: deletes only OBSOLETE/EXPIRED within retention; never DELETE FORCE.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --scope)                SCOPE="${2:?value required}"; shift 2 ;;
    --device)               DEVICE="${2:?value required}"; shift 2 ;;
    --redundancy)           REDUNDANCY="${2:?value required}"; shift 2 ;;
    --recovery-window-days) WINDOW_DAYS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run)    shift ;;   # consumed by require_dry_run
    --force)
      # DELETE FORCE is T3. Refuse and point at the runbook.
      print_banner "$TIER" REVERSIBLE "crosscheck/prune"
      _odb_print_runbook_pointer "$RUNBOOK"
      log_event "$SKILL" "$TASK" T3 true blocked code="$EX_APPROVAL" -- "--force (DELETE FORCE) is T3; use runbook $RUNBOOK"
      exit "$EX_APPROVAL" ;;
    --help|-h)              usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$SCOPE" in obsolete|expired|both) : ;; *) echo "ERROR: invalid --scope" >&2; usage; exit "$EX_USAGE" ;; esac
case "$DEVICE" in disk|sbt|all) : ;; *) echo "ERROR: invalid --device" >&2; usage; exit "$EX_USAGE" ;; esac
if [ -n "$REDUNDANCY" ] && [ -n "$WINDOW_DAYS" ]; then
  echo "ERROR: choose at most one of --redundancy / --recovery-window-days" >&2; exit "$EX_USAGE"
fi

print_banner "$TIER" REVERSIBLE "crosscheck + delete obsolete/expired within retention"
require_dry_run "$@"

# Map device scope to ALLOCATE/CROSSCHECK clauses.
crosscheck_clauses() {
  case "$DEVICE" in
    disk) echo "CROSSCHECK BACKUP DEVICE TYPE DISK; CROSSCHECK ARCHIVELOG ALL;" ;;
    sbt)  echo "CROSSCHECK BACKUP DEVICE TYPE SBT;" ;;
    all)  echo "CROSSCHECK BACKUP; CROSSCHECK COPY; CROSSCHECK ARCHIVELOG ALL;" ;;
  esac
}

# OBSOLETE selector: explicit override, else CONFIGURED retention policy.
obsolete_selector() {
  if [ -n "$REDUNDANCY" ]; then echo "REDUNDANCY $REDUNDANCY";
  elif [ -n "$WINDOW_DAYS" ]; then echo "RECOVERY WINDOW OF $WINDOW_DAYS DAYS";
  else echo ""; fi   # empty => use CONFIGURED policy (DELETE OBSOLETE; / REPORT OBSOLETE;)
}

CC="$(crosscheck_clauses)"
SEL="$(obsolete_selector)"

# Build the preview (REPORT/LIST — read-only) and the action (DELETE NOPROMPT) RMAN.
# build_report <include_crosscheck:yes|no>: in dry-run we pass 'no' so the preview
# truly changes NOTHING (CROSSCHECK reconciles repository record status — it is
# reversible but is still a write, so we omit it under dry-run to honour the
# 'dry-run changes nothing' contract). The --execute path includes CROSSCHECK.
build_report() {
  local include_cc="${1:-yes}"
  local rep=""
  [ "$include_cc" = yes ] && rep="$CC"
  if [ "$SCOPE" = expired ] || [ "$SCOPE" = both ]; then
    rep="$rep LIST EXPIRED BACKUP; LIST EXPIRED ARCHIVELOG ALL;"
  fi
  if [ "$SCOPE" = obsolete ] || [ "$SCOPE" = both ]; then
    if [ -n "$SEL" ]; then rep="$rep REPORT OBSOLETE $SEL;"; else rep="$rep REPORT OBSOLETE;"; fi
  fi
  echo "RUN { $rep }"
}
build_delete() {
  local del="$CC"
  if [ "$SCOPE" = expired ] || [ "$SCOPE" = both ]; then
    del="$del DELETE NOPROMPT EXPIRED BACKUP; DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;"
  fi
  if [ "$SCOPE" = obsolete ] || [ "$SCOPE" = both ]; then
    if [ -n "$SEL" ]; then del="$del DELETE NOPROMPT OBSOLETE $SEL;"; else del="$del DELETE NOPROMPT OBSOLETE;"; fi
  fi
  echo "RUN { $del }"
}

rman_run() {
  local script="$1"
  if ! command -v rman >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "rman binary not found"
    return "$EX_CONNECT"
  fi
  local target="${ODB_RMAN_TARGET:-/}"
  case "$target" in
    */*@*|*password=*) log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "refused plaintext RMAN target"; return "$EX_SECRET" ;;
  esac
  local out rc
  set +e
  out="$(printf '%s\nEXIT;\n' "$script" | rman target "$target" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

# Precheck: target reachable (connect_db is a sourced function; pass it directly).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# Dry-run: REPORT/LIST only (no CROSSCHECK) so the preview changes NOTHING.
# Execute: include CROSSCHECK to reconcile record status before deleting.
if [ "$ODB_DRY_RUN" = true ]; then
  REPORT_SCRIPT="$(build_report no)"
else
  REPORT_SCRIPT="$(build_report yes)"
fi
DELETE_SCRIPT="$(build_delete)"

# Run the report first. In execute mode this CROSSCHECKs (updates AVAILABLE/EXPIRED
# record status — reversible reconciliation, deletes nothing) then REPORTs/LISTs;
# in dry-run it REPORTs/LISTs ONLY (no CROSSCHECK), so nothing is written.
log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok scope="$SCOPE" device="$DEVICE" -- "report preview (crosscheck only under --execute)"
set +e
PREVIEW_OUT="$(rman_run "$REPORT_SCRIPT")"
prc=$?
set -e
printf '%s\n' "$PREVIEW_OUT"
if [ "$prc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$prc" -- "crosscheck/report failed"
  exit "$prc"
fi

# Idempotency: detect "nothing to delete". REPORT OBSOLETE prints
# "no obsolete backups found"; LIST EXPIRED prints nothing / "specification does not match".
nothing_obsolete=1; nothing_expired=1
printf '%s\n' "$PREVIEW_OUT" | grep -Eiq 'no obsolete backups found' || nothing_obsolete=0
printf '%s\n' "$PREVIEW_OUT" | grep -Eiq 'List of (Backup|Archived)' || true
# If neither obsolete nor expired entries are present, treat as noop.
has_expired=0
printf '%s\n' "$PREVIEW_OUT" | grep -Eiq 'EXPIRED' && has_expired=1

if { [ "$SCOPE" = obsolete ] && [ "$nothing_obsolete" -eq 1 ]; } \
   || { [ "$SCOPE" = expired ] && [ "$has_expired" -eq 0 ]; } \
   || { [ "$SCOPE" = both ] && [ "$nothing_obsolete" -eq 1 ] && [ "$has_expired" -eq 0 ]; }; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop scope="$SCOPE" -- "nothing obsolete/expired to delete; idempotent no-op"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  cat >&2 <<EOF
[dry-run] Crosscheck+report shown above. Would DELETE (NOPROMPT, within retention) via:
  rman target <wallet alias or '/'>
  ${DELETE_SCRIPT}
Pass --execute to perform the deletion. (DELETE FORCE is NOT used; that is T3 — see ${RUNBOOK}.)
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop scope="$SCOPE" device="$DEVICE" -- "preview only; --execute to delete obsolete/expired"
  exit "$EX_OK"
fi

# --execute path: perform the scoped DELETE NOPROMPT.
log_event "$SKILL" "$TASK" "$TIER" false ok scope="$SCOPE" device="$DEVICE" -- "deleting obsolete/expired within retention: ${DELETE_SCRIPT}"
set +e
DEL_OUT="$(rman_run "$DELETE_SCRIPT")"
drc=$?
set -e
printf '%s\n' "$DEL_OUT"
if [ "$drc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$drc" -- "delete obsolete/expired failed"
  exit "$drc"
fi

# Capture how many objects were deleted, if RMAN reported it.
deleted_n="$(printf '%s\n' "$DEL_OUT" | grep -Eio 'Deleted [0-9]+ objects' | grep -Eo '[0-9]+' | head -1)"
[ -n "${deleted_n:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false deleted_objects "$deleted_n"

# Postcheck (OBSOLETE scope): re-report; there must now be nothing OBSOLETE left.
if [ "$SCOPE" = obsolete ] || [ "$SCOPE" = both ]; then
  if [ -n "$SEL" ]; then RECHECK="RUN { REPORT OBSOLETE $SEL; }"; else RECHECK="RUN { REPORT OBSOLETE; }"; fi
  set +e
  RECHK_OUT="$(rman_run "$RECHECK")"
  set -e
  if printf '%s\n' "$RECHK_OUT" | grep -Eiq 'no obsolete backups found'; then
    log_event "$SKILL" "$TASK" "$TIER" false ok check="no obsolete remaining" -- "postcheck passed"
  else
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "obsolete backups still present after delete"
    exit "$EX_POSTCHECK"
  fi
fi

# Postcheck (EXPIRED scope): re-list EXPIRED; nothing should remain EXPIRED after
# DELETE EXPIRED (the dangling records were removed). This verifies an expired-only
# delete, which was previously not postchecked.
if [ "$SCOPE" = expired ] || [ "$SCOPE" = both ]; then
  set +e
  EXP_RECHK_OUT="$(rman_run "RUN { LIST EXPIRED BACKUP; LIST EXPIRED ARCHIVELOG ALL; }")"
  set -e
  # A clean state shows no EXPIRED entries; RMAN prints the "List of ..." headers
  # only when matches exist, so the absence of the EXPIRED marker means clean.
  if printf '%s\n' "$EXP_RECHK_OUT" | grep -Eiq 'EXPIRED'; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "expired records still present after delete"
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok check="no expired remaining" -- "postcheck passed"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok scope="$SCOPE" deleted="${deleted_n:-unknown}" -- "crosscheck+delete complete"
exit "$EX_OK"
