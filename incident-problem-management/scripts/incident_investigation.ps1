<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only incident investigation / correlation (self-executes freely)

.DESCRIPTION
  Incident investigation (L2). Behaviour-equivalent to incident_investigation.sh.
  Correlates the incident window across the alert log, ADR incidents, ASH load (top
  waits / SQL) and recent parameter changes through the SQLcl saved connection
  dba_ai_conn (wallet), so a human can build the timeline for an investigation / RCA.
  Read-only: no DML/DDL, no kill, no host action.

  The L3 RCA WRITEUP and the performance-incident war-room are operator-driven and
  live in references/runbooks.md#rca and #war-room.

  Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent (read).
  ASH sections require the Diagnostics Pack license.

.PARAMETER WindowHours
  Investigation window, hours back from now (default 6).
.PARAMETER Incident
  Optional incident/ticket id for log correlation (e.g. INC0012345).
#>
# TIER: T1 | OBSERVE | read-only incident investigation / correlation (self-executes freely)
[CmdletBinding()]
param(
    [int]$WindowHours = 6,
    [string]$Incident,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'incident-investigation-l2'
$Tier  = 'T1'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'incident_investigation.sql'

if ($Help) {
    Write-Host "Usage: incident_investigation.ps1 [-WindowHours N] [-Incident <ID>]"
    Write-Host "  Read-only (T1). RCA writeup / war-room are L3 -> references/runbooks.md#rca, #war-room."
    Write-Host "  Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

if ($Incident -and $Incident -notmatch '^[A-Za-z0-9._-]{3,64}$') {
    Write-Error "ERROR: -Incident '$Incident' is not a valid ticket id."
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only incident investigation (window ${WindowHours}h)"

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$incLabel = if ($Incident) { $Incident } else { 'none' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $incLabel; window_hours = $WindowHours } -Msg 'correlating incident window (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "DEFINE WIN_HOURS=$WindowHours`n@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $rc } -Msg 'investigation query failed'
    exit $rc
}
Write-Output $reportText

function Get-Keyval([string]$text, [string]$key, [string]$default) {
    $m = [regex]::Matches($text, "KEYVAL $key=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $default
}
$alerts = Get-Keyval $reportText 'alert_events_in_window' '0'
$incW   = Get-Keyval $reportText 'incidents_in_window'    '0'
$params = Get-Keyval $reportText 'modified_params'        '0'

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'alert_events_in_window' -Value $alerts
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'incidents_in_window'    -Value $incW

function To-Int([string]$v) { $n = 0; if ([int]::TryParse($v, [ref]$n)) { return $n } return 0 }
if ((To-Int $incW) -gt 0) {
    [Console]::Error.WriteLine("----- $incW ADR incident(s) in window -> consider scripts/collect_diagnostics.ps1 and (if internal) runbooks.md#ora-600-7445 -----")
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $incLabel; alerts = $alerts; incidents = $incW; modified_params = $params } -Msg 'investigation correlation complete'
exit $script:EX_OK
