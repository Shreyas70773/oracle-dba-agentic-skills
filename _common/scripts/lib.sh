#!/usr/bin/env bash
# TIER: T1 | OBSERVE | shared helper library (no standalone action) ; sourced by every oracle-dba skill
#
# oracle-dba-common shared helpers (Linux / POSIX bash).
# Source this from a domain skill script:
#     . "$(dirname "$0")/../../_common/scripts/lib.sh"
#
# Contracts implemented here (see _common/SKILL.md):
#   connect_db              - open SQLcl session via saved named connection dba_ai_conn (wallet-based)
#   log_event               - structured key=value log line to canonical Linux log path
#   require_dry_run         - enforce --dry-run default for T2+ (needs --execute to act)
#   require_approval_token  - refuse T3 actions without a valid human token/ticket
#   precheck / postcheck    - run a guard/verify command, log outcome
#   emit_metric             - append a metric key=value to the structured log
#
# NEVER pass plaintext credentials to any of these. Secrets resolve from the
# Oracle Wallet via the saved connection only.

set -euo pipefail

# ---------------------------------------------------------------------------
# Named exit codes (see SKILL.md section 4). Documented, deterministic.
# ---------------------------------------------------------------------------
readonly EX_OK=0
readonly EX_GENERAL=1
readonly EX_USAGE=2
readonly EX_PRECHECK=3
readonly EX_CONNECT=4
readonly EX_DRYRUN_GUARD=5
readonly EX_APPROVAL=6
readonly EX_POSTCHECK=7
readonly EX_SECRET=8

# ---------------------------------------------------------------------------
# Connection + secret constants. These are the ONLY sanctioned values.
# ---------------------------------------------------------------------------
readonly ODB_CONN_NAME="dba_ai_conn"          # SQLcl saved named connection
readonly ODB_SQLCL_BIN="${ODB_SQLCL_BIN:-sql}" # SQLcl on PATH; override only with a path, never creds
readonly ODB_LOG_ROOT="/var/log/oracle-dba"

# ---------------------------------------------------------------------------
# Internal: ISO-8601 UTC timestamp
# ---------------------------------------------------------------------------
_odb_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---------------------------------------------------------------------------
# Internal: redact anything that looks like a credential before it is logged
# or echoed. Catches user/pass@db, password=..., common secret keys.
# ---------------------------------------------------------------------------
_odb_redact() {
  # reads from stdin, writes redacted text to stdout
  sed -E \
    -e 's#([A-Za-z0-9_]+)/[^ @"]+@#\1/<REDACTED>@#g' \
    -e 's#((password|passwd|pwd|secret|token|identified by)[[:space:]]*[=:]?[[:space:]]*)[^ "]+#\1<REDACTED>#Ig'
}

# ---------------------------------------------------------------------------
# Internal: refuse obvious plaintext-secret arguments. Returns EX_SECRET-worthy
# failure via stderr; callers should treat a non-zero return as fatal.
# ---------------------------------------------------------------------------
_odb_assert_no_plaintext_secret() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      */*@*|*password=*|*passwd=*|*PASSWORD=*|*"identified by "*)
        echo "ERROR: plaintext-credential pattern detected in argument; secrets must come from the Oracle Wallet." >&2
        return "$EX_SECRET"
        ;;
    esac
  done
  return 0
}

# ---------------------------------------------------------------------------
# log_event <skill> <task> <tier> <dry_run:true|false> <outcome> [extra k=v ...] [-- msg...]
# Writes one structured line to the canonical Linux log path and echoes it to stderr.
# Auto-creates the log dir (idempotent). Redacts secrets. Never fails the caller.
# ---------------------------------------------------------------------------
log_event() {
  local skill="${1:?skill required}"; shift
  local task="${1:?task required}"; shift
  local tier="${1:?tier required}"; shift
  local dry_run="${1:?dry_run required}"; shift
  local outcome="${1:?outcome required}"; shift

  local extras="" msg=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--" ]; then shift; msg="$*"; break; fi
    extras="$extras $1"; shift
  done

  local log_dir="$ODB_LOG_ROOT/$skill"
  local log_file="$log_dir/$skill.log"
  mkdir -p "$log_dir" 2>/dev/null || true

  local line
  line="ts=$(_odb_ts) skill=$skill task=$task tier=$tier dry_run=$dry_run outcome=$outcome${extras}"
  [ -n "$msg" ] && line="$line msg=\"$msg\""
  line="$(printf '%s' "$line" | _odb_redact)"

  # stderr for the operator, append to canonical log file for machines.
  printf '%s\n' "$line" >&2
  printf '%s\n' "$line" >> "$log_file" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# emit_metric <skill> <task> <tier> <dry_run> <metric_key> <metric_value>
# Convenience wrapper: logs a metric event (outcome=ok) with metric=key value=val.
# ---------------------------------------------------------------------------
emit_metric() {
  local skill="${1:?}"; local task="${2:?}"; local tier="${3:?}"
  local dry_run="${4:?}"; local key="${5:?}"; local val="${6:?}"
  log_event "$skill" "$task" "$tier" "$dry_run" ok "metric=$key" "value=$val" -- "metric emitted"
}

# ---------------------------------------------------------------------------
# print_banner <tier> <class> <note>
# Prints the runtime risk-tier banner to stderr. tier in T1|T2|T3.
# ---------------------------------------------------------------------------
print_banner() {
  local tier="${1:?}"; local class="${2:?}"; local note="${3:-}"
  printf '# TIER: %s | %s | %s\n' "$tier" "$class" "$note" >&2
}

# ---------------------------------------------------------------------------
# connect_db <skill> <task> <sql-or-@script> [more sqlcl args...]
# Opens a SQLcl session using the SAVED NAMED CONNECTION dba_ai_conn only.
# Credentials resolve from the Oracle Wallet via that connection — never passed here.
# Feeds the given SQL (string) or "@script.sql" on stdin. Returns SQLcl's exit
# status; maps a connect failure to EX_CONNECT for the caller.
#
# Usage:
#   connect_db backup status-check "SELECT status FROM v\$instance;"
#   connect_db backup run-backup   "@rman_status.sql"
# ---------------------------------------------------------------------------
connect_db() {
  local skill="${1:?skill required}"; shift
  local task="${1:?task required}"; shift
  local sql="${1:?sql or @script required}"; shift

  # Guard: never accept inline credentials.
  if ! _odb_assert_no_plaintext_secret "$sql" "$@"; then
    log_event "$skill" "$task" T1 false fail code="$EX_SECRET" -- "refused: plaintext secret in connect_db"
    return "$EX_SECRET"
  fi

  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$skill" "$task" T1 false fail code="$EX_CONNECT" -- "sqlcl binary '$ODB_SQLCL_BIN' not found"
    return "$EX_CONNECT"
  fi

  # -name dba_ai_conn  -> use the saved, wallet-backed connection (no user/pass on argv).
  # -S quiet banner, -L no reconnect loop so a bad connect fails fast.
  local out rc
  set +e
  out="$(printf '%s\nEXIT\n' "$sql" | "$ODB_SQLCL_BIN" -S -L -name "$ODB_CONN_NAME" "$@" 2>&1)"
  rc=$?
  set -e

  # Echo SQLcl output (redacted) for the operator / capture by caller.
  printf '%s\n' "$out" | _odb_redact

  if [ "$rc" -ne 0 ]; then
    log_event "$skill" "$task" T1 false fail code="$EX_CONNECT" conn="$ODB_CONN_NAME" -- "sqlcl exited $rc"
    return "$EX_CONNECT"
  fi
  return "$EX_OK"
}

# ---------------------------------------------------------------------------
# require_dry_run "$@"
# Enforces the T2+ contract: --dry-run is the DEFAULT; the script must NOT act
# unless --execute is explicitly passed. Sets the global ODB_DRY_RUN accordingly.
#
#   ODB_DRY_RUN=true   -> preview only (default, or explicit --dry-run)
#   ODB_DRY_RUN=false  -> act for real (only when --execute given)
#
# Returns EX_OK in both modes; the CALLER inspects $ODB_DRY_RUN to decide whether
# to perform the action or just print it. (No exit here so dry-run can run safely.)
# ---------------------------------------------------------------------------
ODB_DRY_RUN=true
require_dry_run() {
  ODB_DRY_RUN=true
  local a
  for a in "$@"; do
    case "$a" in
      --execute) ODB_DRY_RUN=false ;;
      --dry-run) ODB_DRY_RUN=true ;;
    esac
  done
  export ODB_DRY_RUN
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] DEFAULT preview mode. No changes will be made. Pass --execute to act." >&2
  else
    echo "[execute] --execute supplied: changes WILL be made." >&2
  fi
  return "$EX_OK"
}

# ---------------------------------------------------------------------------
# guard_blocked_dry_run <skill> <task> <tier>
# Call this in an action path when ODB_DRY_RUN=true and you intend to STOP before
# a real mutating step (use when you cannot meaningfully "preview"). Logs blocked
# and returns EX_DRYRUN_GUARD so the caller can exit cleanly.
# ---------------------------------------------------------------------------
guard_blocked_dry_run() {
  local skill="${1:?}"; local task="${2:?}"; local tier="${3:?}"
  log_event "$skill" "$task" "$tier" true blocked code="$EX_DRYRUN_GUARD" -- "dry-run guard: --execute required to act"
  return "$EX_DRYRUN_GUARD"
}

# ---------------------------------------------------------------------------
# require_approval_token <skill> <task> <runbook_path> [token]
# T3 GATE. Destructive/recovery/HA/structural actions NEVER self-execute.
# The operator must supply a non-empty human approval token/ticket (e.g. a change
# ticket id) either as the 4th arg or via env ODB_APPROVAL_TOKEN. If absent/invalid,
# prints the runbook pointer and returns EX_APPROVAL (caller must exit non-zero).
#
# A valid token is: non-empty, not a placeholder, and matches the optional pattern
# in ODB_APPROVAL_PATTERN (default: looks like CHG/INC/ticket id, >=4 chars).
# ---------------------------------------------------------------------------
require_approval_token() {
  local skill="${1:?}"; local task="${2:?}"; local runbook="${3:?runbook path required}"
  local token="${4:-${ODB_APPROVAL_TOKEN:-}}"
  local pattern="${ODB_APPROVAL_PATTERN:-^[A-Za-z0-9._-]{4,}$}"

  case "$token" in
    ""|CHANGE_ME|TODO|placeholder|none|None|NONE)
      _odb_print_runbook_pointer "$runbook"
      log_event "$skill" "$task" T3 true blocked code="$EX_APPROVAL" -- "T3 blocked: no valid approval token; runbook: $runbook"
      return "$EX_APPROVAL"
      ;;
  esac

  if ! printf '%s' "$token" | grep -Eq "$pattern"; then
    _odb_print_runbook_pointer "$runbook"
    log_event "$skill" "$task" T3 true blocked code="$EX_APPROVAL" -- "T3 blocked: approval token failed validation; runbook: $runbook"
    return "$EX_APPROVAL"
  fi

  # Token accepted. Do NOT log the token value itself.
  log_event "$skill" "$task" T3 false ok approval=accepted -- "T3 approval token accepted; proceeding under operator authority"
  return "$EX_OK"
}

_odb_print_runbook_pointer() {
  local runbook="${1:?}"
  cat >&2 <<EOF

================================================================================
  TIER-3 ACTION BLOCKED — NO AUTO-EXECUTION
  This action is destructive / recovery / HA / structural and will NOT run
  automatically. Follow the runbook below and supply an approval token/ticket
  (--token <TICKET> or ODB_APPROVAL_TOKEN=<TICKET>) only after pre-flight checks.

    RUNBOOK: $runbook

  The runbook PRINTS exact, copy-pasteable commands for a human operator.
================================================================================
EOF
}

# ---------------------------------------------------------------------------
# precheck <skill> <task> <tier> <description> -- <command...>
# Runs a read-only guard command. If it fails, logs outcome=fail with EX_PRECHECK
# and returns EX_PRECHECK so the caller aborts BEFORE acting.
#   precheck backup nightly T2 "instance OPEN" -- bash -c 'connect_db backup chk "SELECT 1 FROM dual;"'
# ---------------------------------------------------------------------------
precheck() {
  local skill="${1:?}"; local task="${2:?}"; local tier="${3:?}"; local desc="${4:?}"
  shift 4
  [ "${1:-}" = "--" ] && shift
  local rc
  set +e
  "$@" >/dev/null 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$skill" "$task" "$tier" "${ODB_DRY_RUN:-true}" fail code="$EX_PRECHECK" check="$desc" -- "precheck failed (rc=$rc)"
    return "$EX_PRECHECK"
  fi
  log_event "$skill" "$task" "$tier" "${ODB_DRY_RUN:-true}" ok check="$desc" -- "precheck passed"
  return "$EX_OK"
}

# ---------------------------------------------------------------------------
# postcheck <skill> <task> <tier> <description> -- <command...>
# Verifies the action achieved its goal. On failure logs EX_POSTCHECK and returns it.
# ---------------------------------------------------------------------------
postcheck() {
  local skill="${1:?}"; local task="${2:?}"; local tier="${3:?}"; local desc="${4:?}"
  shift 4
  [ "${1:-}" = "--" ] && shift
  local rc
  set +e
  "$@" >/dev/null 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$skill" "$task" "$tier" "${ODB_DRY_RUN:-false}" fail code="$EX_POSTCHECK" check="$desc" -- "postcheck failed (rc=$rc)"
    return "$EX_POSTCHECK"
  fi
  log_event "$skill" "$task" "$tier" "${ODB_DRY_RUN:-false}" ok check="$desc" -- "postcheck passed"
  return "$EX_OK"
}
