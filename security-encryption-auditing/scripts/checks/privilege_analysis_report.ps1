<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only privilege-analysis results report (self-executes freely)

.DESCRIPTION
  Privilege analysis — REPORT half (L2). Reads USED/UNUSED privileges captured by a
  named DBMS_PRIVILEGE_CAPTURE policy via sql/privilege_analysis_report.sql through the
  SQLcl saved connection dba_ai_conn. Read-only: never revokes. Behaviour-equivalent to
  privilege_analysis_report.sh. Oracle 19c and 23ai EE.

.PARAMETER Capture
  Capture policy name (default APP_LEAST_PRIV).
#>
# TIER: T1 | OBSERVE | read-only privilege-analysis results report
[CmdletBinding()]
param(
    [string]$Capture = 'APP_LEAST_PRIV',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'priv-analysis-report-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'privilege_analysis_report.sql'

if ($Help) {
    Write-Output "Usage: privilege_analysis_report.ps1 [-Capture NAME]"
    Write-Output "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

if ($Capture -notmatch '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_USAGE } -Msg 'invalid capture name'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only privilege-analysis results report'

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
    -Extra @{ capture = $Capture } -Msg 'reporting privilege-analysis results (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE CAP_NAME=$Capture`n@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'privilege-analysis report query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$exists    = Get-KeyVal $reportText 'capture_exists'
$used      = Get-KeyVal $reportText 'used_sysprivs'
$unusedSys = Get-KeyVal $reportText 'unused_sysprivs'
$unusedObj = Get-KeyVal $reportText 'unused_objprivs'

if ($used)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'used_sysprivs' -Value $used }
if ($unusedSys) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unused_sysprivs' -Value $unusedSys }
if ($unusedObj) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unused_objprivs' -Value $unusedObj }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

if ($exists -ne 'YES') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'no_capture'; capture = $Capture } -Msg 'capture does not exist — start one with privilege_analysis.ps1 -Action start (T2)'
} elseif ((Test-Num $unusedSys) -and ([double]$unusedSys -gt 0)) {
    $uoAttr = if ($unusedObj) { $unusedObj } else { '0' }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'unused_privileges'; unused_sys = $unusedSys; unused_obj = $uoAttr } -Msg 'UNUSED privileges present — review for least-privilege REVOKE (runbook #priv-analysis)'
}

$exAttr = if ($exists) { $exists } else { 'NO' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ capture = $Capture; exists = $exAttr } -Msg 'privilege-analysis report complete'

exit $script:EX_OK
