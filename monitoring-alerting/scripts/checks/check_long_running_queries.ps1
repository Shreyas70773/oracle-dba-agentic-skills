<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only long-running query / operation monitor (self-executes freely)

.DESCRIPTION
  Long-running query monitoring (L1). Runs sql/long_running_queries.sql through the SQLcl
  saved connection dba_ai_conn (wallet-backed). Read-only over GV$SESSION_LONGOPS /
  GV$SESSION / GV$SQL. Does NOT kill anything (a separate, gated action).
  Behaviour-equivalent to check_long_running_queries.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER MinSecs        Report operations/sessions running >= this many seconds (default 300).
.PARAMETER MaxActiveSecs  Flag when the longest active session exceeds this many seconds (default 1800).
#>
# TIER: T1 | OBSERVE | read-only long-running query report
[CmdletBinding()]
param(
    [int]$MinSecs = 300,
    [int]$MaxActiveSecs = 1800,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'long-running-queries-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'long_running_queries.sql'

if ($Help) {
    Write-Host "Usage: check_long_running_queries.ps1 [-MinSecs N] [-MaxActiveSecs N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only long-running query report'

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
    -Extra @{ min_secs = $MinSecs; max_active_secs = $MaxActiveSecs } -Msg 'collecting long-running queries (read-only)'

$sqlInput = "DEFINE min_secs=$MinSecs`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'long-running query query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL' -or $v -eq 'NA') { return $false }
    return ($v -match '^[0-9]+$')
}

$longops    = Get-KeyVal $reportText 'longops_running'
$longActive = Get-KeyVal $reportText 'long_active_sessions'
$maxActive  = Get-KeyVal $reportText 'max_active_secs'

if (Test-Num $longops)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'longops_running' -Value $longops }
if (Test-Num $longActive) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'long_active_sessions' -Value $longActive }
if (Test-Num $maxActive)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_active_secs' -Value $maxActive }

$findings = 0
if ((Test-Num $maxActive) -and ([int]$maxActive -gt $MaxActiveSecs)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'long_running_session'; secs = $maxActive; threshold = $MaxActiveSecs } `
        -Msg 'active session running beyond threshold; review SQL/plan (terminating a session is a separate gated action)'
    $findings++
} elseif ((Test-Num $longActive) -and ([int]$longActive -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'long_active_present'; count = $longActive; min_secs = $MinSecs } `
        -Msg 'sessions active past min-secs threshold (under hard limit); watch for runaway SQL'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'long-running query report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'long-running query report complete; within thresholds'
}

exit $script:EX_OK
