<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only failed-login / security-event review (self-executes freely)

.DESCRIPTION
  Failed login / security event review (L1). Runs sql/security_events.sql through the
  SQLcl saved connection dba_ai_conn (wallet-backed). Read-only — surfaces signals,
  never acts. Behaviour-equivalent to security_event_review.sh. Oracle 19c and 23ai EE.

.PARAMETER Days
  Window in days (default 1).
.PARAMETER MaxFailedLogons
  Finding if failed logons in window exceed this (default 25).
#>
# TIER: T1 | OBSERVE | read-only security-event review
[CmdletBinding()]
param(
    [int]$Days = 1,
    [int]$MaxFailedLogons = 25,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'security'
$Task  = 'security-events-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'security_events.sql'

if ($Help) {
    Write-Output "Usage: security_event_review.ps1 [-Days N] [-MaxFailedLogons N]"
    Write-Output "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only security-event review'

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
    -Extra @{ days = $Days } -Msg 'reviewing security events (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE DAYS=$Days`n@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'security event query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$failedLogons  = Get-KeyVal $reportText 'failed_logons_window'
$distinctUsers = Get-KeyVal $reportText 'distinct_failed_logon_users'
$locked        = Get-KeyVal $reportText 'locked_accounts'
$grants        = Get-KeyVal $reportText 'grants_in_window'

if ($failedLogons)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_logons_window' -Value $failedLogons }
if ($distinctUsers) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'distinct_failed_logon_users' -Value $distinctUsers }
if ($locked)        { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'locked_accounts' -Value $locked }
if ($grants)        { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'grants_in_window' -Value $grants }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$findings = 0
if ((Test-Num $failedLogons) -and ([double]$failedLogons -gt $MaxFailedLogons)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'brute_force_suspected'; count = $failedLogons; threshold = $MaxFailedLogons } -Msg 'failed logons in window exceed threshold (possible brute force)'
    $findings++
}
if ((Test-Num $grants) -and ([double]$grants -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'privilege_changes'; count = $grants } -Msg 'GRANT/REVOKE activity in window — review for unauthorised escalation'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'security event review complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'security event review complete; no threshold findings'
}

exit $script:EX_OK
