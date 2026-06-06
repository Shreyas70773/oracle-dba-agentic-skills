<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only performance first-response triage (self-executes freely)

.DESCRIPTION
  L1 first response when "the database is slow". Runs the read-only triage snapshot
  (sql/perf_triage.sql) via the SQLcl saved connection dba_ai_conn (wallet-backed):
  instance state, active session load, current top waits, blocking chains, top SQL,
  and tablespace pressure. Read-only: NO DML/DDL, no mutation. Safe anytime/scheduled.
  Findings are SURFACED and logged, not acted on. Behaviour-equivalent to perf_triage.sh.

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).

.PARAMETER MaxTbsPct
  Warn if any tablespace exceeds this percent used (default 90).
.PARAMETER BlockWarnSecs
  Warn if any session has been blocked longer than this many seconds (default 30).
#>
# TIER: T1 | OBSERVE | read-only performance triage report
[CmdletBinding()]
param(
    [int]$MaxTbsPct = 90,
    [int]$BlockWarnSecs = 30,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'performance-tuning'
$Task  = 'perf-triage-l1'
$Tier  = 'T1'

# This script lives in scripts/checks/, so _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'perf_triage.sql'

if ($Help) {
    Write-Host "Usage: perf_triage.ps1 [-MaxTbsPct N] [-BlockWarnSecs N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only performance triage report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# Precheck: instance reachable via the saved connection (read-only probe).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'collecting performance triage snapshot (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'perf triage query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$active  = Get-KeyVal $reportText 'active_user_sessions'
$blocked = Get-KeyVal $reportText 'blocked_sessions'
$longblk = Get-KeyVal $reportText 'longest_block_secs'
$maxtbs  = Get-KeyVal $reportText 'max_tbs_pct_used'
$cpubusy = Get-KeyVal $reportText 'host_cpu_busy_pct'

if ($active)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'active_user_sessions' -Value $active }
if ($blocked) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'blocked_sessions' -Value $blocked }
if ($longblk) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'longest_block_secs' -Value $longblk }
if ($maxtbs)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'max_tbs_pct_used' -Value $maxtbs }
if ($cpubusy -and $cpubusy -ne 'NULL') { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'host_cpu_busy_pct' -Value $cpubusy }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$findings = 0
if ((Test-Num $longblk) -and ([double]$longblk -gt $BlockWarnSecs)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'blocking_session'; longest_block_secs = $longblk; threshold = $BlockWarnSecs } `
        -Msg 'session blocked beyond threshold; consider kill_session workflow'
    $findings++
}
if ((Test-Num $maxtbs) -and ([double]$maxtbs -gt $MaxTbsPct)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'tablespace_pressure'; max_tbs_pct_used = $maxtbs; threshold = $MaxTbsPct } `
        -Msg 'tablespace usage exceeds threshold'
    $findings++
}
if ((Test-Num $cpubusy) -and ([double]$cpubusy -gt 90)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'high_host_cpu'; host_cpu_busy_pct = $cpubusy } `
        -Msg 'host CPU utilization high; review top SQL / sessions'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'perf triage complete WITH findings (review above; next: AWR/ASH/ADDM, top_sql, blockers)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'perf triage complete; no threshold findings'
}

exit $script:EX_OK
