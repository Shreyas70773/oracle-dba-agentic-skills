# TIER: T1 | OBSERVE | read-only licensable feature / option usage report
#
# License / inventory reclamation evidence (L2 task, T1 mechanism) for Oracle
# 19c & 23ai, EE, single_instance / Data Guard, on-prem. Behaviour-equivalent to
# license_inventory.sh.
#
# What it does:
#   * Runs sql/license_usage_report.sql through the SQLcl saved connection
#     dba_ai_conn (wallet) to document which licensable options/features the
#     database used (DBA_FEATURE_USAGE_STATISTICS, V$OPTION, PDB count, core
#     footprint) so entitlements can be RECLAIMED when the DB is retired.
#   * Pure read-only: no DML/DDL, no -Execute. Emits KEYVAL + a metric.
#
# NOTE: This is operational evidence, NOT a contractual license-position statement.
#   Final reclamation (returning entitlements, CMDB/OEM update, LMS posture) is a
#   T3 runbook action -> references/runbooks.md#license-reclaim.
#
# Usage:
#   .\license_inventory.ps1 [-Help]
#
# Exit codes: 0 ok, 4 connect.

[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'license-inventory'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only license/feature-usage report ; no changes'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 20 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Connect-Db signals failure via its RETURN VALUE (last pipeline element), not
# $LASTEXITCODE. Capture the whole stream, split off the trailing rc, keep the text.
$res = @(Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/license_usage_report.sql")
$rc  = if ($res.Count -gt 0) { $res[-1] } else { $script:EX_CONNECT }
$out = if ($res.Count -gt 1) { ($res[0..($res.Count - 2)] | Out-String) } else { '' }
Write-Output $out

if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "license report failed (rc=$rc)"
    exit $script:EX_CONNECT
}

$m = [regex]::Match($out, '(?m)^KEYVAL features_currently_used=(\d+)')
if ($m.Success) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'features_currently_used' -Value $m.Groups[1].Value }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'license/feature usage captured for reclamation'
exit $script:EX_OK
