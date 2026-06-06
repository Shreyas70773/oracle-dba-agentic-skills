# TIER: T1 | OBSERVE | read-only data-retention / archival compliance snapshot
#
# Data archival & retention compliance reporting (L3 task; the read-only EVIDENCE
# half is T1 here, the ENFORCEMENT/purge half is T3 -> references\runbooks.md).
# For Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
# Behaviour-equivalent to retention_compliance.sh.
#
# What it does:
#   * Runs sql/retention_compliance_report.sql through the SQLcl saved connection
#     dba_ai_conn (wallet): app data footprint, ILM/ADO policies, Flashback Data
#     Archive assignments. Proves the retention posture for compliance sign-off.
#   * Pure read-only: no DML/DDL, no -Execute. Emits KEYVAL + a metric.
#
# Usage:
#   .\retention_compliance.ps1 [-Help]
#
# Exit codes: 0 ok, 4 connect.

[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'retention-compliance'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../../sql'

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'read-only retention/archival compliance report ; no changes'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 18 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

# Connect-Db signals failure via its RETURN VALUE (last pipeline element), not
# $LASTEXITCODE. Capture the whole stream, split off the trailing rc, keep the text.
$res = @(Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/retention_compliance_report.sql")
$rc  = if ($res.Count -gt 0) { $res[-1] } else { $script:EX_CONNECT }
$out = if ($res.Count -gt 1) { ($res[0..($res.Count - 2)] | Out-String) } else { '' }
Write-Output $out

if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "retention compliance report failed (rc=$rc)"
    exit $script:EX_CONNECT
}

$m = [regex]::Match($out, '(?m)^KEYVAL fda_tracked_tables=(\d+)')
if ($m.Success) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fda_tracked_tables' -Value $m.Groups[1].Value }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'retention/archival compliance posture captured'
exit $script:EX_OK
