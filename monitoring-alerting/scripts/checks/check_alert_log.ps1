<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only alert-log error monitor (self-executes freely)

.DESCRIPTION
  Alert log error monitoring (L1). Scans the alert log for ORA-/critical patterns SINCE a
  persisted watermark, so re-runs only report NEW errors (idempotent). Primary mechanism is
  ADRCI on the host. Read-only: never edits/purges the alert log or ADR.
  Behaviour-equivalent to check_alert_log.sh. Runs on Oracle 19c and 23ai (ADRCI on both).

.PARAMETER AdrHome    ADR home (e.g. diag/rdbms/<db>/<inst>); default: single ADRCI home.
.PARAMETER SinceMins  First-run lookback window in minutes (default 60).
.PARAMETER Pattern    Extra regex OR'd with the default ORA-/critical set.
#>
# TIER: T1 | OBSERVE | read-only alert-log error scan
[CmdletBinding()]
param(
    [string]$AdrHome = '',
    [int]$SinceMins = 60,
    [string]$Pattern = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'alert-log-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

# NOTE: use 'ORA-[0-9]+' (NOT 'ORA-0+[0-9]+'): Oracle error numbers are not all leading-zero
# (e.g. ORA-19809/ORA-19804 FRA-full, ORA-1578) so a leading-zero-anchored regex silently
# misses them. Behaviour-equivalent to check_alert_log.sh.
$DefaultPattern = 'ORA-[0-9]+|TNS-[0-9]+|ORA-00600|ORA-07445|ORA-04031|ORA-01578|ORA-19809|ORA-19804|Corrupt|deadlock|terminating the instance|PMON failed|Instance terminated'
$CriticalPattern = 'ORA-00600|ORA-07445|ORA-01578|Corrupt|terminating the instance|Instance terminated'

$WatermarkDir  = Join-Path $script:ODB_LOG_ROOT $Skill
$WatermarkFile = Join-Path $WatermarkDir 'alert-log.watermark'

if ($Help) {
    Write-Host "Usage: check_alert_log.ps1 [-AdrHome HOME] [-SinceMins N] [-Pattern REGEX] [-Help]"
    Write-Host "  Read-only (T1). Host-level ADRCI scan; idempotent via a persisted watermark."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only alert-log error scan'

if (-not (Get-Command adrci -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'adrci not found on PATH (set ORACLE_HOME/bin); cannot scan alert log'
    exit $script:EX_PRECHECK
}

if (-not (Test-Path $WatermarkDir)) { New-Item -ItemType Directory -Force -Path $WatermarkDir | Out-Null }

# Lower time bound: persisted watermark, else now - SinceMins.
$sinceTs = $null
if ((Test-Path -LiteralPath $WatermarkFile) -and ((Get-Item $WatermarkFile).Length -gt 0)) {
    $sinceTs = (Get-Content -LiteralPath $WatermarkFile -Tail 1).Trim()
}
if (-not $sinceTs) {
    $sinceTs = (Get-Date).ToUniversalTime().AddMinutes(-$SinceMins).ToString('yyyy-MM-dd HH:mm:ss')
}
$nowTs = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')

$effectivePattern = $DefaultPattern
if ($Pattern) { $effectivePattern = "$DefaultPattern|$Pattern" }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ since = "`"$sinceTs`"" } -Msg 'scanning alert log for ORA-/critical entries since watermark (read-only)'

$adrPre = ''
if ($AdrHome) { $adrPre = "set home $AdrHome; " }
$adrCmd = "${adrPre}show alert -p `"message_time > '$sinceTs'`" -term"

$alertOut = (& adrci "exec=$adrCmd" 2>&1 | Out-String)
$adrRc = $LASTEXITCODE
if ($null -eq $adrRc) { $adrRc = 0 }

if ($adrRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL; rc = $adrRc } -Msg 'adrci scan failed (check ADR home / permissions)'
    exit $script:EX_GENERAL
}

$lines = $alertOut -split "`r?`n"
$matchLines    = @($lines | Where-Object { $_ -match $effectivePattern })
$matchCount    = $matchLines.Count
$criticalCount = @($matchLines | Where-Object { $_ -match $CriticalPattern }).Count

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'alert_errors_new' -Value "$matchCount"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'alert_critical_new' -Value "$criticalCount"

if ($matchCount -gt 0) { $matchLines | ForEach-Object { Write-Output $_ } }

$findings = 0
if ($criticalCount -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'alert_critical_errors'; count = $criticalCount } `
        -Msg 'CRITICAL alert-log entries (ORA-00600/07445/corruption/termination); engage Oracle Support and capture incident packages via ADRCI'
    $findings++
} elseif ($matchCount -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'alert_errors'; count = $matchCount } `
        -Msg 'new ORA-/error entries in alert log since last scan; review above'
    $findings++
}

# Advance the watermark (idempotent).
Set-Content -LiteralPath $WatermarkFile -Value $nowTs -Encoding utf8

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings; watermark = "`"$nowTs`"" } -Msg 'alert-log scan WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0; watermark = "`"$nowTs`"" } -Msg 'alert-log scan complete; no new errors since last watermark'
}

exit $script:EX_OK
