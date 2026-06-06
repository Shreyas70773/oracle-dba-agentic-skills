<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only session / connection count monitor (self-executes freely)

.DESCRIPTION
  Session / connection count monitoring (L1). Runs sql/session_count.sql through the SQLcl
  saved connection dba_ai_conn (wallet-backed). Read-only over V$RESOURCE_LIMIT / V$SESSION.
  Watches approach to PROCESSES/SESSIONS limits (ORA-00018/ORA-00020) and abnormal totals.
  Behaviour-equivalent to check_session_count.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER WarnPct  Warn when processes/sessions exceed this percent of limit (default 80).
.PARAMETER CritPct  Critical when they exceed this percent of limit (default 90).
#>
# TIER: T1 | OBSERVE | read-only session count report
[CmdletBinding()]
param(
    [int]$WarnPct = 80,
    [int]$CritPct = 90,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'session-count-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'session_count.sql'

if ($Help) {
    Write-Host "Usage: check_session_count.ps1 [-WarnPct N] [-CritPct N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only session count report'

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
    -Extra @{ warn_pct = $WarnPct; crit_pct = $CritPct } -Msg 'collecting session counts (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'session count query failed'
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
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$total   = Get-KeyVal $reportText 'sessions_total'
$active  = Get-KeyVal $reportText 'sessions_active'
$blocked = Get-KeyVal $reportText 'sessions_blocked'
$procPct = Get-KeyVal $reportText 'processes_pct_of_limit'
$sessPct = Get-KeyVal $reportText 'sessions_pct_of_limit'

if (Test-Num $total)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sessions_total' -Value $total }
if (Test-Num $active)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sessions_active' -Value $active }
if (Test-Num $blocked) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sessions_blocked' -Value $blocked }
if (Test-Num $procPct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'processes_pct_of_limit' -Value $procPct }
if (Test-Num $sessPct) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'sessions_pct_of_limit' -Value $sessPct }

$findings = 0
function Test-Pct([string]$Label, [string]$Pct) {
    if ((Test-Num $Pct) -and ([double]$Pct -ge $CritPct)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = "${Label}_critical"; pct = $Pct; threshold = $CritPct } `
            -Msg "$Label near init limit (CRITICAL); risk of ORA-00018/ORA-00020 blocking new logins"
        return 1
    } elseif ((Test-Num $Pct) -and ([double]$Pct -ge $WarnPct)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = "${Label}_warn"; pct = $Pct; threshold = $WarnPct } `
            -Msg "$Label approaching init limit (WARN)"
        return 1
    }
    return 0
}
$findings += Test-Pct 'processes' $procPct
$findings += Test-Pct 'sessions'  $sessPct

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'session count report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'session count report complete; within thresholds'
}

exit $script:EX_OK
