<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only hang / deadlock analysis (self-executes freely)

.DESCRIPTION
  Hang / deadlock analysis (L2). Behaviour-equivalent to hang_deadlock_analyze.sh.
  Runs the read-only blocking-tree + lock-wait + deadlock report through the SQLcl
  saved connection dba_ai_conn (wallet), then classifies whether a true hang is
  suspected. Read-only: it NEVER kills a session and NEVER takes an oradebug
  hanganalyze / systemstate dump - those are T3 operator actions in
  references/runbooks.md#hang-deadlock.

  Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent (read).

.PARAMETER BlockSecs
  Treat a block held longer than N seconds as actionable (default 60).
#>
# TIER: T1 | OBSERVE | read-only hang / deadlock analysis (self-executes freely)
[CmdletBinding()]
param(
    [int]$BlockSecs = 60,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'hang-deadlock-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'hang_deadlock_analyze.sql'
$Runbook = 'references/runbooks.md#hang-deadlock'

if ($Help) {
    Write-Host "Usage: hang_deadlock_analyze.ps1 [-BlockSecs N]"
    Write-Host "  Read-only (T1). Killing a blocker / hanganalyze / systemstate are T3 -> $Runbook."
    Write-Host "  Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only hang / deadlock analysis (no kill, no dump)'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'collecting hang/deadlock snapshot (read-only)'
$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'hang/deadlock query failed'
    exit $rc
}
Write-Output $reportText

function Get-Keyval([string]$text, [string]$key, [string]$default) {
    $m = [regex]::Matches($text, "KEYVAL $key=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $default
}
$blocked   = Get-Keyval $reportText 'blocked_sessions'   '0'
$roots     = Get-Keyval $reportText 'root_blockers'      '0'
$longest   = Get-Keyval $reportText 'longest_block_secs' '0'
$deadlocks = Get-Keyval $reportText 'deadlocks_7d'       '0'
$hang      = Get-Keyval $reportText 'hang_suspected'     'false'

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blocked_sessions'   -Value $blocked
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'longest_block_secs' -Value $longest
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'deadlocks_7d'       -Value $deadlocks

function To-Int([string]$v) { $n = 0; if ([int]::TryParse($v, [ref]$n)) { return $n } return 0 }
$longestI = To-Int $longest
$blockedI = To-Int $blocked
$deadI    = To-Int $deadlocks

$findings = 0
if ($hang -eq 'true') {
    $banner = @"
================================================================================
  HANG SUSPECTED - an INACTIVE root blocker is holding while others wait.
  Killing a blocker / oradebug hanganalyze / systemstate dump are TIER-3 actions.
  DO NOT self-execute. Follow the runbook (operator + approval token):
      $Runbook
  blocked_sessions=$blocked root_blockers=$roots longest_block_secs=$longest
================================================================================
"@
    [Console]::Error.WriteLine($banner)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'hang_suspected'; blocked = $blocked; longest_secs = $longest } -Msg "hang suspected; route to $Runbook"
    $findings++
} elseif ($blockedI -gt 0 -and $longestI -gt $BlockSecs) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'long_block'; blocked = $blocked; longest_secs = $longest; threshold = $BlockSecs } -Msg "long blocking chain; kill is T3 -> $Runbook"
    $findings++
}
if ($deadI -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ finding = 'deadlocks'; count = $deadlocks } -Msg 'ORA-00060 deadlocks recorded in last 7d (app design issue)'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = $findings } -Msg 'hang/deadlock analysis complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ findings = 0 } -Msg 'hang/deadlock analysis complete; no actionable blocking'
}
exit $script:EX_OK
