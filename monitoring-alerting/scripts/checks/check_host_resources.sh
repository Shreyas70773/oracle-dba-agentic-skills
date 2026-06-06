#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only host CPU / memory / IO monitor (self-executes freely)
#
# Host CPU / memory / IO monitoring (L1). Host-level collection (cannot go via SQLcl MCP):
#   CPU  : vmstat (idle -> used%) with a /proc/loadavg fallback.
#   MEM  : /proc/meminfo (MemAvailable vs MemTotal).
#   IO   : iostat (%util) if available; otherwise reports io_util=NA (not a failure).
# Read-only: collects metrics only, never tunes the OS. Emits metrics + threshold findings.
#
# Linux. Runs regardless of Oracle version (it is an OS metric collector for the DB host).
# Idempotent (read-only sampling).
#
# Usage:
#   check_host_resources.sh [--cpu-warn N] [--mem-warn N] [--io-warn N] [--help]
#     --cpu-warn N  Flag when CPU used% >= N (default 85).
#     --mem-warn N  Flag when memory used% >= N (default 90).
#     --io-warn N   Flag when busiest device %util >= N (default 90).
#
# Exit codes: 0 ok (incl. findings), 2 usage.

set -euo pipefail

SKILL="monitoring"
TASK="host-resources-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

CPU_WARN=85
MEM_WARN=90
IO_WARN=90

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--cpu-warn N] [--mem-warn N] [--io-warn N] [--help]
  --cpu-warn N  Flag when CPU used% >= N (default $CPU_WARN).
  --mem-warn N  Flag when memory used% >= N (default $MEM_WARN).
  --io-warn N   Flag when busiest device %util >= N (default $IO_WARN).
  Read-only (T1). Host metric collector (vmstat / /proc / iostat). Never tunes the OS.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cpu-warn) CPU_WARN="${2:?value required}"; shift 2 ;;
    --mem-warn) MEM_WARN="${2:?value required}"; shift 2 ;;
    --io-warn)  IO_WARN="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

for v in "$CPU_WARN" "$MEM_WARN" "$IO_WARN"; do
  case "$v" in ''|*[!0-9]*) echo "ERROR: thresholds must be integers" >&2; exit "$EX_USAGE" ;; esac
done

print_banner "$TIER" OBSERVE "read-only host CPU/memory/IO report"

log_event "$SKILL" "$TASK" "$TIER" false ok cpu_warn="$CPU_WARN" mem_warn="$MEM_WARN" io_warn="$IO_WARN" -- "collecting host CPU/memory/IO (read-only)"

# ---- CPU used% ------------------------------------------------------------
cpu_used="NA"
if command -v vmstat >/dev/null 2>&1; then
  # second sample row is the steady-state reading; last column is idle.
  idle="$(vmstat 1 2 2>/dev/null | tail -1 | awk '{print $(NF)}')"
  case "$idle" in ''|*[!0-9]*) idle="" ;; esac
  [ -n "$idle" ] && cpu_used="$(awk "BEGIN{printf \"%.0f\", 100 - $idle}")"
fi
if [ "$cpu_used" = "NA" ] && [ -r /proc/loadavg ] && [ -r /proc/cpuinfo ]; then
  load1="$(awk '{print $1}' /proc/loadavg)"
  ncpu="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
  [ "$ncpu" -lt 1 ] && ncpu=1
  cpu_used="$(awk "BEGIN{v=100*$load1/$ncpu; if(v>100)v=100; printf \"%.0f\", v}")"
fi

# ---- Memory used% ---------------------------------------------------------
mem_used="NA"
if [ -r /proc/meminfo ]; then
  mem_total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
  mem_avail="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
  if [ -n "$mem_total" ] && [ -n "$mem_avail" ] && [ "$mem_total" -gt 0 ]; then
    mem_used="$(awk "BEGIN{printf \"%.0f\", 100*($mem_total-$mem_avail)/$mem_total}")"
  fi
fi

# ---- IO busiest device %util ---------------------------------------------
io_util="NA"
if command -v iostat >/dev/null 2>&1; then
  # -x extended stats; second sample; %util is the last column.
  io_util="$(iostat -x 1 2 2>/dev/null | awk '
    /^Device/ {dev=1; next}
    dev && NF>1 {u=$(NF); if (u+0>max) max=u}
    END {if (max=="") print "NA"; else printf "%.0f", max}')"
  case "$io_util" in ''|*[!0-9]*) io_util="NA" ;; esac
fi

_num() { case "${1:-}" in ''|NA|NULL) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
_num "$cpu_used" && emit_metric "$SKILL" "$TASK" "$TIER" false host_cpu_used_pct "$cpu_used"
_num "$mem_used" && emit_metric "$SKILL" "$TASK" "$TIER" false host_mem_used_pct "$mem_used"
_num "$io_util"  && emit_metric "$SKILL" "$TASK" "$TIER" false host_io_busiest_util_pct "$io_util"

printf 'host CPU used%%=%s  MEM used%%=%s  IO busiest util%%=%s\n' "$cpu_used" "$mem_used" "$io_util"

findings=0
if _num "$cpu_used" && [ "$cpu_used" -ge "$CPU_WARN" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=cpu_high pct="$cpu_used" threshold="$CPU_WARN" -- "host CPU utilisation at/over threshold"
  findings=$((findings + 1))
fi
if _num "$mem_used" && [ "$mem_used" -ge "$MEM_WARN" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=mem_high pct="$mem_used" threshold="$MEM_WARN" -- "host memory utilisation at/over threshold (swap risk)"
  findings=$((findings + 1))
fi
if _num "$io_util" && [ "$io_util" -ge "$IO_WARN" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=io_high pct="$io_util" threshold="$IO_WARN" -- "busiest block device near saturation"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "host resource report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "host resource report complete; within thresholds"
fi

exit "$EX_OK"
