<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only blocking-lock monitor (self-executes freely)

.DESCRIPTION
  Blocking lock monitoring (L1). Runs sql/blocking_locks.sql through the SQLcl saved
  connection dba_ai_conn (wallet-backed). Read-only over GV$SESSION / GV$LOCK: surfaces
  blocker->waiter chains. Does NOT kill sessions (a separate, gated action).
  Behaviour-equivalent to check_blocking_locks.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER MaxBlockSecs
  Flag when any session has been blocked longer than this many seconds (default 120).
#>
# TIER: T1 | OBSERVE | read-only blocking lock report
[CmdletBinding()]
param(
    [int]$MaxBlockSecs = 120,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'blocking-locks-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'blocking_locks.sql'

if ($Help) {
    Write-Host "Usage: check_blocking_locks.ps1 [-MaxBlockSecs N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only blocking lock report'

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
    -Extra @{ max_block_secs = $MaxBlockSecs } -Msg 'collecting blocking locks (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'blocking lock query failed'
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

$blocked  = Get-KeyVal $reportText 'blocked_sessions'
$blockers = Get-KeyVal $reportText 'blocking_sessions'
$maxSecs  = Get-KeyVal $reportText 'max_block_secs'

if (Test-Num $blocked)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blocked_sessions' -Value $blocked }
if (Test-Num $blockers) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blocking_sessions' -Value $blockers }
if (Test-Num $maxSecs)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_block_secs' -Value $maxSecs }

$findings = 0
if ((Test-Num $maxSecs) -and ([int]$maxSecs -gt $MaxBlockSecs)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'blocking_lock_long'; secs = $maxSecs; threshold = $MaxBlockSecs; blocked = $blocked } `
        -Msg 'session(s) blocked beyond threshold; review blocker chain (KILL SESSION is a separate gated action)'
    $findings++
} elseif ((Test-Num $blocked) -and ([int]$blocked -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'blocking_present'; blocked = $blocked; blockers = $blockers } `
        -Msg 'blocking chains present (under time threshold); watch for escalation'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'blocking lock report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'blocking lock report complete; no blocking detected'
}

exit $script:EX_OK
