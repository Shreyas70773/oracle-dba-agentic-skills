<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only listener status monitor (self-executes freely)

.DESCRIPTION
  Listener status monitoring (L1). Host-level: runs `lsnrctl status` (and optional tnsping)
  under the Oracle/Grid owner. Read-only — never starts/stops/reloads the listener (that is
  the gated runbook references/runbooks.md#listener-restart). Parses READY service handlers,
  emits metrics; a DOWN listener is a finding, not a crash.
  Behaviour-equivalent to check_listener.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER ListenerName  Listener to query with lsnrctl status (default LISTENER).
.PARAMETER TnspingAlias  Optionally tnsping this alias for end-to-end reachability.
#>
# TIER: T1 | OBSERVE | read-only listener status report
[CmdletBinding()]
param(
    [string]$ListenerName = 'LISTENER',
    [string]$TnspingAlias = '',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'listener-status-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: check_listener.ps1 [-ListenerName NAME] [-TnspingAlias ALIAS] [-Help]"
    Write-Host "  Read-only (T1). Host-level (lsnrctl/tnsping). Never starts/stops the listener;"
    Write-Host "  to restart see references/runbooks.md#listener-restart (T3, human-gated)."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only listener status report'

if (-not (Get-Command lsnrctl -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_PRECHECK } -Msg 'lsnrctl not found on PATH (set ORACLE_HOME/bin); cannot check listener'
    exit $script:EX_PRECHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ listener = $ListenerName } -Msg 'collecting listener status (read-only)'

$statusOut = (& lsnrctl status $ListenerName 2>&1 | Out-String)
$lsnrRc = $LASTEXITCODE
if ($null -eq $lsnrRc) { $lsnrRc = 0 }

Write-Output $statusOut

$readyCount = ([regex]::Matches($statusOut, '(?im)status READY')).Count

$listenerUp = 0
if (($lsnrRc -eq 0) -and ($statusOut -match '(?i)The command completed successfully')) {
    $listenerUp = 1
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'listener_up' -Value "$listenerUp"
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'listener_ready_services' -Value "$readyCount"

$findings = 0
if ($listenerUp -ne 1) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'listener_down'; listener = $ListenerName; rc = $lsnrRc } `
        -Msg 'listener is DOWN / not responding; see references/runbooks.md#listener-restart'
    $findings++
} elseif ($readyCount -eq 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'no_ready_services'; listener = $ListenerName } `
        -Msg 'listener up but NO READY service handlers (instances not registered); ALTER SYSTEM REGISTER, see runbooks.md#listener-restart'
    $findings++
}

if ($TnspingAlias -and (Get-Command tnsping -ErrorAction SilentlyContinue)) {
    $tnsOut = (& tnsping $TnspingAlias 2>&1 | Out-String)
    $tnsRc = $LASTEXITCODE
    if ($null -eq $tnsRc) { $tnsRc = 0 }
    Write-Output $tnsOut
    if (($tnsRc -eq 0) -and ($tnsOut -match '(?im)^OK')) {
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tnsping_ok' -Value '1'
    } else {
        Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tnsping_ok' -Value '0'
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = 'tnsping_failed'; alias = $TnspingAlias } -Msg 'tnsping to alias failed; service may be unreachable'
        $findings++
    }
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'listener status report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'listener status report complete; listener up with READY services'
}

exit $script:EX_OK
