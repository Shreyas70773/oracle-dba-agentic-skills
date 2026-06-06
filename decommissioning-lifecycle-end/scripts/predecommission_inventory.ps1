# TIER: T1 | OBSERVE | read-only pre-decommission inventory + readiness snapshot
#
# Pre-decommission inventory (L2 task, T1 mechanism) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to
# predecommission_inventory.sh.
#
# What it does:
#   * Runs sql/predecommission_inventory.sql through the SQLcl saved connection
#     dba_ai_conn (wallet) to capture identity, size, schemas, sessions, links,
#     jobs, Data Guard role and last-backup age BEFORE a database is retired.
#   * Pure read-only: no DML/DDL, no -Execute. Emits KEYVAL lines + a metric.
#
# Usage:
#   .\predecommission_inventory.ps1 [-Help]
#
# Exit codes: 0 ok, 4 connect.

[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'predecommission-inventory'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only pre-decommission inventory ; no changes'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 16 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Connect-Db signals failure via its RETURN VALUE (last pipeline element), not
# $LASTEXITCODE. Capture the whole stream, split off the trailing rc, keep the text.
$res = @(Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/predecommission_inventory.sql")
$rc  = if ($res.Count -gt 0) { $res[-1] } else { $script:EX_CONNECT }
$out = if ($res.Count -gt 1) { ($res[0..($res.Count - 2)] | Out-String) } else { '' }
Write-Output $out

if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "inventory query failed (rc=$rc)"
    exit $script:EX_CONNECT
}

# Surface the active-session count as a metric for trend/threshold tooling.
$m = [regex]::Match($out, '(?m)^KEYVAL active_user_sessions=(\d+)')
if ($m.Success) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'active_user_sessions' -Value $m.Groups[1].Value }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'pre-decommission inventory captured'
exit $script:EX_OK
