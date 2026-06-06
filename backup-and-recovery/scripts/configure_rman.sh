#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# configure_rman.sh - Apply persistent RMAN CONFIGURE settings: retention policy,
# channels/parallelism, compression, encryption-aware, control file + spfile
# autobackup, archivelog deletion policy. Sources oracle-dba-common helpers.
#
#   --dry-run (DEFAULT) SHOW ALL + print the exact CONFIGURE plan; change nothing.
#   --execute           apply CONFIGURE (idempotent: RMAN no-ops unchanged values),
#                       then SHOW ALL postcheck.
#   Idempotent: re-applying identical settings is harmless; CONFIGURE is
#               declarative. The dry-run shows current vs desired.
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_RETENTION       default "RECOVERY WINDOW OF 14 DAYS"  (or "REDUNDANCY 2")
#   ODB_PARALLELISM     default 4
#   ODB_DEVTYPE         DISK | SBT_TAPE                       (default DISK)
#   ODB_COMPRESS        BASIC|LOW|MEDIUM|HIGH                 (default MEDIUM; ACO for non-BASIC)
#   ODB_AUTOBACKUP_FMT  autobackup format                    (default FRA: '%F')
#   ODB_ENCRYPTION      ON | OFF                              (default ON; transparent/TDE only)
#   ODB_TOPOLOGY        single_instance | data_guard         (default single_instance)
#
# ENCRYPTION-AWARE: ON enables TRANSPARENT (TDE-wallet) encryption only; we never
# embed a password key. If no keystore is open, RMAN simply backs up unencrypted
# until the wallet is opened. Password-based keys must come from the wallet.
#
# 19c & 23ai EE: identical CONFIGURE syntax. data_guard uses APPLIED-ON-STANDBY
# archivelog deletion policy. See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="backup"
TASK="configure-rman"
TIER="T2"
RMAN_TEMPLATE="$SCRIPT_DIR/../rman/configure.rman"

ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
ODB_RMAN_TARGET="${ODB_RMAN_TARGET:-/}"
ODB_RMAN_CATALOG="${ODB_RMAN_CATALOG:-}"

RETENTION="${ODB_RETENTION:-RECOVERY WINDOW OF 14 DAYS}"
PARALLELISM="${ODB_PARALLELISM:-4}"
DEVTYPE="${ODB_DEVTYPE:-DISK}"
COMPRESS="${ODB_COMPRESS:-MEDIUM}"
AUTOBACKUP_FMT="${ODB_AUTOBACKUP_FMT:-%F}"
ENCRYPTION="${ODB_ENCRYPTION:-ON}"
TOPOLOGY="${ODB_TOPOLOGY:-single_instance}"

print_banner "$TIER" "REVERSIBLE" "RMAN persistent CONFIGURE + autobackup ; --dry-run default, --execute to act"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute]
  Reads desired settings from ODB_* env vars (see header). --dry-run shows
  current vs desired and prints the CONFIGURE plan; --execute applies it.
EOF
}
for a in "$@"; do case "$a" in -h|--help) usage; exit "$EX_OK";; esac; done

require_dry_run "$@"

case "$ODB_RMAN_TARGET$ODB_RMAN_CATALOG" in
  */*@*|*password=*|*PASSWORD=*)
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext RMAN credential detected; use a wallet-backed connect identifier"
    exit "$EX_SECRET" ;;
esac

build_rman_connect() {
  local conn="TARGET $ODB_RMAN_TARGET"
  [ -n "$ODB_RMAN_CATALOG" ] && conn="$conn CATALOG $ODB_RMAN_CATALOG"
  printf '%s' "$conn"
}

# Render configure.rman: substitute DEFINEs and pick encryption / DG variants.
render_template() {
  local out="$1"
  awk \
    -v retention="$RETENTION" -v parallelism="$PARALLELISM" -v devtype="$DEVTYPE" \
    -v compress="$COMPRESS" -v fmt="$AUTOBACKUP_FMT" -v enc="$ENCRYPTION" -v topo="$TOPOLOGY" '
    {
      line=$0
      gsub(/&&RETENTION/, retention, line)
      gsub(/&&PARALLELISM/, parallelism, line)
      gsub(/&&DEVTYPE/, devtype, line)
      gsub(/&&COMPRESS/, compress, line)
      gsub(/&&AUTOBACKUP_FMT/, fmt, line)

      # Encryption variant: OFF replaces the ON line.
      if (enc=="OFF" && line ~ /^CONFIGURE ENCRYPTION FOR DATABASE ON;/) {
        line="CONFIGURE ENCRYPTION FOR DATABASE OFF;"
      }

      # Data Guard: prefer APPLIED ON ALL STANDBY archivelog deletion policy.
      if (topo=="data_guard" && line ~ /^CONFIGURE ARCHIVELOG DELETION POLICY/) {
        line="CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY BACKED UP 1 TIMES TO DEVICE TYPE " devtype ";"
      }
      print line
    }
  ' "$RMAN_TEMPLATE" > "$out"
}

run_rman_file() {
  # $1 rendered file ; $2 = "APPLY" or "SHOW"
  local rendered="$1" mode="$2"
  local connect; connect="$(build_rman_connect)"
  local rc=0
  if [ "$mode" = "SHOW" ]; then
    set +e
    "$ODB_RMAN_BIN" $connect <<'RMAN' 2>&1 | _odb_redact
SHOW ALL;
EXIT
RMAN
    rc=${PIPESTATUS[0]}
    set -e
  else
    set +e
    "$ODB_RMAN_BIN" $connect @"$rendered" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
  fi
  return "$rc"
}

main() {
  if ! command -v "$ODB_RMAN_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "rman binary '$ODB_RMAN_BIN' not found"
    exit "$EX_CONNECT"
  fi

  local stamp; stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local rendered="/tmp/odb_${SKILL}_${TASK}_${stamp}.rman"
  render_template "$rendered"

  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok retention="${RETENTION// /_}" parallelism="$PARALLELISM" devtype="$DEVTYPE" compress="$COMPRESS" encryption="$ENCRYPTION" topology="$TOPOLOGY" -- "desired RMAN configuration computed"

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] CURRENT configuration (SHOW ALL):" >&2
    run_rman_file "$rendered" SHOW || true
    echo "[dry-run] DESIRED CONFIGURE plan (would be applied with --execute):" >&2
    # Print the rendered CONFIGURE commands (no execution).
    grep -E '^CONFIGURE ' "$rendered" >&2 || true
    rm -f "$rendered"
    log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed current vs desired CONFIGURE; changed nothing"
    exit "$EX_OK"
  fi

  if ! run_rman_file "$rendered" APPLY; then
    rm -f "$rendered"
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "RMAN CONFIGURE apply failed"
    exit "$EX_GENERAL"
  fi
  rm -f "$rendered"

  # postcheck: autobackup must be ON and a retention policy must be set.
  verify_config() {
    local connect; connect="$(build_rman_connect)"
    local out
    out="$("$ODB_RMAN_BIN" $connect <<'RMAN' 2>&1
SHOW CONTROLFILE AUTOBACKUP;
SHOW RETENTION POLICY;
EXIT
RMAN
)"
    printf '%s' "$out" | grep -qi 'AUTOBACKUP ON' && \
    ! printf '%s' "$out" | grep -qi 'RETENTION POLICY TO NONE'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "autobackup ON + retention policy set" -- verify_config; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "configuration verification failed after apply"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false rman_configured 1
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "RMAN persistent configuration applied and verified"
  exit "$EX_OK"
}

main
