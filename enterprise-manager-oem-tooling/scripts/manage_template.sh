#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_template.sh - OEM (Cloud Control) monitoring template management via emcli.
# A monitoring template is a reusable set of metrics/thresholds/policies that is
# APPLIED to targets. All actions here are reversible / re-runnable:
#   - list   : list monitoring templates (read-only; always safe; behaves T1)
#   - export : export a template definition to an XML file (read-only; safe)
#   - create : create/import a template from an exported XML file
#              (idempotent: noop if a template with the same name already exists)
#   - apply  : apply a template to one or more targets (reversible: re-apply, or
#              apply a different/baseline template to revert; previewable)
#   - delete : delete a template (reversible: re-create from the exported XML)
#
# Routing: emcli is a HOST-boundary tool (OMS/client), NOT reachable through the
# SQLcl MCP server (restrict level 4 = no host commands). It therefore runs as a
# generated script (candidate to later front a guarded "oracle-dba-ops" MCP).
# Repository READS for idempotency probes go through dba_ai_conn (sql/*.sql) and the
# emcli get_* verbs; emcli's own view is authoritative for template existence.
#
# Secrets: emcli authenticates via a pre-established session ("emcli login" out of
# band, credentials from the Oracle Wallet / external store). This script NEVER
# accepts a password on argv/env and refuses plaintext-credential patterns.
#
# Usage:
#   manage_template.sh list   [--target-type TYPE]
#   manage_template.sh export --name NAME --type TYPE --file /path/tmpl.xml --execute
#   manage_template.sh create --name NAME --type TYPE --file /path/tmpl.xml --execute
#   manage_template.sh apply  --name NAME --targets "t1:type;t2:type" [--copy] --execute
#   manage_template.sh delete --name NAME --execute
#
# 19c & 23ai: emcli verbs (list_templates / describe_template, export_template,
# create_template, apply_template, delete_template) are EM-version-driven, not
# DB-version-driven, and behave identically against a 19c or 23ai repository DB.
# See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="oem"
TIER="T2"
ODB_EMCLI_BIN="${ODB_EMCLI_BIN:-emcli}"

ACTION="${1:-}"; [ "$#" -gt 0 ] && shift || true

# Preserve original (post-action) args so require_dry_run still sees
# --dry-run/--execute after the parse loop below shifts them away.
ORIG_ARGS=("$@")

NAME=""; TYPE=""; FILE=""; TARGETS=""; TARGET_TYPE_FILTER=""; COPY=false

usage() {
  cat >&2 <<EOF
Usage:
  $(basename "$0") list   [--target-type TYPE]
  $(basename "$0") export --name NAME --type TYPE --file /path/tmpl.xml --execute
  $(basename "$0") create --name NAME --type TYPE --file /path/tmpl.xml --execute
  $(basename "$0") apply  --name NAME --targets "t1:type;t2:type" [--copy] --execute
  $(basename "$0") delete --name NAME --execute
T2: --dry-run is the DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in out-of-band (wallet). No credentials on argv.
  --copy : apply with replace/copy semantics (template overwrites target settings).
EOF
}

case "$ACTION" in
  list|export|create|apply|delete) : ;;
  -h|--help|"") usage; [ -z "$ACTION" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown action '$ACTION'" >&2; usage; exit "$EX_USAGE" ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)        NAME="${2:?}"; shift 2 ;;
    --type)        TYPE="${2:?}"; shift 2 ;;
    --file)        FILE="${2:?}"; shift 2 ;;
    --targets)     TARGETS="${2:?}"; shift 2 ;;
    --target-type) TARGET_TYPE_FILTER="${2:?}"; shift 2 ;;
    --copy)        COPY=true; shift ;;
    --dry-run|--execute) shift ;;            # consumed by require_dry_run
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "OEM monitoring template management via emcli ; --dry-run default, --execute to act"
require_dry_run ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

TASK="template-$ACTION"

# Reject plaintext-credential patterns anywhere in the parameters.
if ! _odb_assert_no_plaintext_secret "$NAME" "$TYPE" "$FILE" "$TARGETS"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext credential pattern in argument; emcli must use a wallet-backed session"
  exit "$EX_SECRET"
fi

if ! command -v "$ODB_EMCLI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "emcli binary '$ODB_EMCLI_BIN' not found on PATH"
  exit "$EX_CONNECT"
fi

emcli_session_ok() { "$ODB_EMCLI_BIN" sync >/dev/null 2>&1; }

run_emcli() {  # echoes (redacted) output, returns emcli rc
  local out rc
  set +e
  out="$("$ODB_EMCLI_BIN" "$@" 2>&1)"; rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

# Idempotency probe: does a template with this name already exist?
template_exists() {
  local n="$1"
  "$ODB_EMCLI_BIN" list_templates 2>/dev/null | grep -Eq "(^|[[:space:]\"])${n}([[:space:]\"]|$)"
}

require_arg() { [ -n "$2" ] || { echo "ERROR: $1 required for action '$ACTION'" >&2; usage; exit "$EX_USAGE"; }; }

guard_session() {
  if ! precheck "$SKILL" "$TASK" "$TIER" "emcli session active" -- emcli_session_ok; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "no active emcli session; run 'emcli login' (wallet) out of band first"
    exit "$EX_PRECHECK"
  fi
}

case "$ACTION" in
  list)
    log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "listing OEM monitoring templates (read-only)"
    if [ -n "$TARGET_TYPE_FILTER" ]; then
      run_emcli list_templates -target_type="$TARGET_TYPE_FILTER" || true
    else
      run_emcli list_templates || true
    fi
    log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "template listing complete"
    exit "$EX_OK" ;;

  export)
    # Export is read-only on the repository (writes a local XML file). Treated T1-ish
    # but kept under the T2 wrapper because it writes to the filesystem.
    require_arg "--name" "$NAME"; require_arg "--type" "$TYPE"; require_arg "--file" "$FILE"
    guard_session
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN export_template -name=\"$NAME\" -target_type=\"$TYPE\" -output_file=\"$FILE\"" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop template="$NAME" -- "dry-run: printed export_template plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli export_template -name="$NAME" -target_type="$TYPE" -output_file="$FILE"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" template="$NAME" -- "export_template failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "exported template file exists" -- test -s "$FILE"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false templates_exported 1
    log_event "$SKILL" "$TASK" "$TIER" false ok template="$NAME" file="$FILE" -- "template exported (definition saved for re-create)"
    exit "$EX_OK" ;;

  create)
    require_arg "--name" "$NAME"; require_arg "--type" "$TYPE"; require_arg "--file" "$FILE"
    guard_session
    if [ ! -s "$FILE" ]; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" file="$FILE" -- "template XML file not found / empty"
      exit "$EX_PRECHECK"
    fi
    if template_exists "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop template="$NAME" -- "template already exists; nothing to create (idempotent noop)"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN create_template -input_file=template:\"$FILE\" -name=\"$NAME\" -target_type=\"$TYPE\"" >&2
      echo "[dry-run] (reversible: '$(basename "$0") delete --name $NAME --execute' removes it)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop template="$NAME" -- "dry-run: printed create_template plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli create_template -input_file="template:$FILE" -name="$NAME" -target_type="$TYPE"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" template="$NAME" -- "create_template failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "template now exists" -- template_exists "$NAME"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false templates_created 1
    log_event "$SKILL" "$TASK" "$TIER" false ok template="$NAME" type="$TYPE" -- "template created (delete to reverse)"
    exit "$EX_OK" ;;

  apply)
    require_arg "--name" "$NAME"; require_arg "--targets" "$TARGETS"
    guard_session
    if ! template_exists "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" template="$NAME" -- "template does not exist; create/import it first"
      exit "$EX_PRECHECK"
    fi
    # -copy_mode: with --copy the template REPLACES target metric settings (override);
    # default merges/keeps target-specific overrides. Both are reversible by re-apply.
    COPY_MODE="false"; [ "$COPY" = "true" ] && COPY_MODE="true"
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN apply_template -name=\"$NAME\" -targets=\"$TARGETS\" -copy_mode=$COPY_MODE" >&2
      echo "[dry-run] (reversible: apply a baseline/previous template to the same targets to revert)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop template="$NAME" targets="${TARGETS// /_}" -- "dry-run: printed apply_template plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli apply_template -name="$NAME" -targets="$TARGETS" -copy_mode="$COPY_MODE"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" template="$NAME" -- "apply_template failed"
      exit "$EX_GENERAL"
    fi
    # Postcheck: template still exists (application is async on the OMS; full
    # convergence is verified in OEM). Existence + non-error rc is the gate here.
    if ! postcheck "$SKILL" "$TASK" "$TIER" "template still present after apply" -- template_exists "$NAME"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false templates_applied 1
    log_event "$SKILL" "$TASK" "$TIER" false ok template="$NAME" targets="${TARGETS// /_}" -- "template applied (re-apply a baseline template to revert)"
    exit "$EX_OK" ;;

  delete)
    require_arg "--name" "$NAME"
    guard_session
    if ! template_exists "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop template="$NAME" -- "template not present; nothing to delete (idempotent noop)"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN delete_template -name=\"$NAME\"" >&2
      echo "[dry-run] (reversible: re-create from the exported XML via '$(basename "$0") create --name $NAME --type <type> --file <xml> --execute')" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop template="$NAME" -- "dry-run: printed delete_template plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli delete_template -name="$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" template="$NAME" -- "delete_template failed"
      exit "$EX_GENERAL"
    fi
    if template_exists "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" template="$NAME" -- "template still present after delete"
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false templates_deleted 1
    log_event "$SKILL" "$TASK" "$TIER" false ok template="$NAME" -- "template deleted (re-create from exported XML to reverse)"
    exit "$EX_OK" ;;
esac
