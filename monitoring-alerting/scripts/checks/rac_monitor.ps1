<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only RAC node / clusterware monitor (self-executes freely)

.DESCRIPTION
  RAC node & instance monitoring (L1, host/clusterware half). Host-level: wraps
  `crsctl status resource -t`, `crsctl check cluster -all`, and (optionally)
  `srvctl status database/scan/asm`. Read-only — uses ONLY `status`/`check` verbs, never
  start/stop/relocate (those are references/runbooks.md#rac-node-recovery). Complements the
  in-DB check_rac_instance.ps1. Behaviour-equivalent to rac_monitor.sh. Runs on 19c/23ai GI.

.PARAMETER Db  DB_UNIQUE_NAME for srvctl status database -d (per-instance running state).
#>
# TIER: T1 | OBSERVE | read-only RAC node/clusterware report
[CmdletBinding()]
param(
    [string]$Db = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'rac-node-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: rac_monitor.ps1 [-Db DB_UNIQUE_NAME] [-Help]"
    Write-Host "  Read-only (T1). Host clusterware (crsctl/srvctl) STATUS only. Never starts/stops resources;"
    Write-Host "  for node/instance recovery see references/runbooks.md#rac-node-recovery (T3, human-gated)."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only RAC node/clusterware report'

if (-not (Get-Command crsctl -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'crsctl not found on PATH (set Grid Infrastructure bin); cannot check clusterware'
    exit $script:EX_PRECHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Msg 'collecting RAC node/clusterware status (read-only)'

$clusterOut = (& crsctl check cluster -all 2>&1 | Out-String)
& crsctl check crs *> $null
$crsLocalRc = $LASTEXITCODE
if ($null -eq $crsLocalRc) { $crsLocalRc = 0 }
$resOut = (& crsctl status resource -t 2>&1 | Out-String)

Write-Output $clusterOut
Write-Output $resOut

$offlineCount = ([regex]::Matches($resOut, 'OFFLINE')).Count
$onlineCount  = ([regex]::Matches($resOut, 'ONLINE')).Count

$crsUp = 0; if ($crsLocalRc -eq 0) { $crsUp = 1 }
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'crs_local_up' -Value "$crsUp"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'crs_resources_online' -Value "$onlineCount"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'crs_resources_offline' -Value "$offlineCount"

$instNotRunning = 0
if ($Db -and (Get-Command srvctl -ErrorAction SilentlyContinue)) {
    $dbOut = (& srvctl status database -d $Db 2>&1 | Out-String)
    Write-Output $dbOut
    $instNotRunning = ([regex]::Matches($dbOut, 'is not running')).Count
    Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'db_instances_not_running' -Value "$instNotRunning"
    Write-Output ((& srvctl status scan 2>&1 | Out-String))
    Write-Output ((& srvctl status asm  2>&1 | Out-String))
}

$findings = 0
if ($crsUp -ne 1) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'crs_down' } -Msg 'local CRS stack not healthy (crsctl check crs failed); see references/runbooks.md#rac-node-recovery'
    $findings++
}
if ($offlineCount -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'crs_resources_offline'; count = $offlineCount } `
        -Msg 'clusterware resource(s) OFFLINE (node/VIP/SCAN/ASM/instance); review and see runbooks.md#rac-node-recovery'
    $findings++
}
if ($instNotRunning -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'db_instances_not_running'; count = $instNotRunning; db = $Db } `
        -Msg 'RAC database instance(s) not running; see runbooks.md#rac-node-recovery'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'RAC node/clusterware report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'RAC node/clusterware report complete; cluster healthy'
}

exit $script:EX_OK
