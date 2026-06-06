<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only audit-trail report (self-executes freely)

.DESCRIPTION
  Audit report generation (L1). Runs sql/audit_report.sql through the SQLcl saved
  connection dba_ai_conn (wallet-backed). Read-only: no DML/DDL, no audit purge.
  Behaviour-equivalent to audit_report.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER Days
  Audit window in days (default 1).
.PARAMETER MaxFailed
  Emit a finding if failed audited actions in window exceed this (default 50).
#>
# TIER: T1 | OBSERVE | read-only audit-trail report
[CmdletBinding()]
param(
    [int]$Days = 1,
    [int]$MaxFailed = 50,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'audit-report-l1'
$Tier  = 'T1'

# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'audit_report.sql'

if ($Help) {
    Write-Output "Usage: audit_report.ps1 [-Days N] [-MaxFailed N]"
    Write-Output "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only audit-trail report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ days = $Days } -Msg 'generating audit report (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE DAYS=$Days`n@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'audit report query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$enabledPol = Get-KeyVal $reportText 'enabled_unified_policies'
$events     = Get-KeyVal $reportText 'unified_events_window'
$failed     = Get-KeyVal $reportText 'failed_actions_window'
$unifiedOn  = Get-KeyVal $reportText 'unified_auditing'

if ($enabledPol) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'enabled_unified_policies' -Value $enabledPol }
if ($events)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unified_events_window' -Value $events }
if ($failed)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_actions_window' -Value $failed }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$findings = 0
if ((Test-Num $enabledPol) -and ([double]$enabledPol -eq 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'no_enabled_audit_policies' } -Msg 'no Unified Audit policies are enabled — auditing may be ineffective'
    $findings++
}
if ((Test-Num $failed) -and ([double]$failed -gt $MaxFailed)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'high_failed_actions'; count = $failed; threshold = $MaxFailed } -Msg 'failed audited actions exceed threshold'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ unified_auditing = "$unifiedOn"; findings = $findings } -Msg 'audit report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ unified_auditing = "$unifiedOn"; findings = 0 } -Msg 'audit report complete; no threshold findings'
}

exit $script:EX_OK
