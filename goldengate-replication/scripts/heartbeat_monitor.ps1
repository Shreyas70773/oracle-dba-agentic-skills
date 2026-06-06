# TIER: T1 | OBSERVE | read-only GoldenGate heartbeat-table health + freshness
#
# Monitors the GoldenGate automatic heartbeat (ADD HEARTBEATTABLE) for OGG 19c & 21c+
# against Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
# Behaviour-equivalent to heartbeat_monitor.sh.
#
# What it does (READ-ONLY):
#   * Runs sql/heartbeat_status.sql via dba_ai_conn: confirms the heartbeat is INSTALLED,
#     measures seed-row FRESHNESS (stall early-warning), reports per-path lag.
#   * Compares worst freshness against -Stale and emits a severity metric.
#
# Mostly in-database (heartbeat tables/views via dba_ai_conn); the wrapper adds
# threshold logic, metrics, and structured logging. No ggsci call here.
#
# Credentials: SQLcl via the wallet-backed saved connection dba_ai_conn. No plaintext.
#
# Usage:
#   .\heartbeat_monitor.ps1 [-Stale SEC] [-Help]
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect).

[CmdletBinding()]
param(
    [int]$Stale = 120,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
$Skill = 'goldengate'
$Task  = 'heartbeat-monitor'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 24 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }

Write-Banner -Tier $Tier -Class 'OBSERVE' -Note 'heartbeat table health (read-only)'

if (-not (Get-Command $script:ODB_SQLCL_BIN -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('ERROR: sqlcl not on PATH; heartbeat monitoring requires the DB connection.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'sqlcl not found'
    exit $script:EX_CONNECT
}

[Console]::Error.WriteLine('----- GoldenGate heartbeat status (heartbeat_status.sql via dba_ai_conn) -----')
$sql = "DEFINE HB_STALE_SEC=$Stale`n@$SqlDir/heartbeat_status.sql"
# Connect-Db streams the redacted SQL text to the pipeline and RETURNS its rc as the
# final pipeline element (the trailing `return $EX_OK|$EX_CONNECT`). Capture the whole
# pipeline as an array: the last element is the real rc (mirrors the .sh's set +e / $?),
# the rest is the SQL text. Do NOT parse a number off the tail of stdout.
$hbResult = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)
if ($hbResult.Count -gt 0) {
    $rc    = [int]$hbResult[-1]
    $hbOut = ($hbResult[0..($hbResult.Count - 2)] -join "`n")
} else {
    $rc = $script:EX_OK; $hbOut = ''
}
Write-Output $hbOut

if ($rc -ne $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg 'heartbeat_status.sql failed'
    exit $script:EX_CONNECT
}

function Get-KeyVal {
    param([string]$Key)
    $m = [regex]::Match($hbOut, "KEYVAL $Key=([^\s]+)")
    if ($m.Success) { return $m.Groups[1].Value } else { return $null }
}
$installed = Get-KeyVal 'heartbeat_installed'
$maxAge    = Get-KeyVal 'max_heartbeat_age_sec'
$over      = Get-KeyVal 'paths_over_threshold'

$sev = 'ok'; $sevNum = 0
if ($installed -eq '0') {
    $sev = 'warning'; $sevNum = 1
}
elseif ($maxAge -match '^\d+$') {
    $ageInt = [int]$maxAge
    if ($ageInt -ge ($Stale * 2)) { $sev = 'critical'; $sevNum = 2 }
    elseif ($ageInt -ge $Stale)   { $sev = 'warning';  $sevNum = 1 }
}

$instVal = if ($installed) { $installed } else { 'unknown' }
$ageVal  = if ($maxAge)    { $maxAge }    else { 'NULL' }
$overVal = if ($over)      { $over }      else { '0' }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'heartbeat_installed' -Value $instVal
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'heartbeat_max_age_sec' -Value $ageVal
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'heartbeat_paths_over_threshold' -Value $overVal
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'heartbeat_severity_numeric' -Value "$sevNum"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ installed = $instVal; max_age_sec = $ageVal; stale = $Stale; severity = $sev } -Msg 'heartbeat monitor reported'
exit $script:EX_OK
