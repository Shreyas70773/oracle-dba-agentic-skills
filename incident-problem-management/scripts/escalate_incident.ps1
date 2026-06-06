<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Escalation per escalation matrix (L1). Behaviour-equivalent to escalate_incident.sh.
  Maps an incident severity to the next escalation tier from the local matrix and (on
  -Execute) records a REVERSIBLE escalation note in the incident ledger. Ledger /
  notification action only - it never touches the database.

  The actual notification transport is environment-specific: if ODB_ESCALATE_HOOK is
  set to an executable, it is invoked with (incident, severity, target) so a site can
  wire its own pager/Slack/ServiceNow without secrets in this file.

  Idempotent: escalating to the SAME tier again today -> no-op. 19c/23ai-agnostic.

.PARAMETER Incident
  Incident/ticket id (e.g. INC0012345).
.PARAMETER Severity
  Incident severity (SEV1 highest .. SEV4 lowest).
.PARAMETER Execute
  Record the escalation note (+ run ODB_ESCALATE_HOOK if set). Without it: dry-run (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Incident,
    [string]$Severity,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'escalate'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Ledger = if ($env:ODB_INCIDENT_LEDGER) { $env:ODB_INCIDENT_LEDGER } else { Join-Path (Join-Path $script:ODB_LOG_ROOT $Skill) 'incident_ledger.tsv' }
$Hook   = $env:ODB_ESCALATE_HOOK

function Get-EscTarget([string]$sev) {
    switch ($sev) {
        'SEV1' { if ($env:ODB_ESC_SEV1) { $env:ODB_ESC_SEV1 } else { 'DBA-oncall+manager+incident-commander (page now, 15m)' } }
        'SEV2' { if ($env:ODB_ESC_SEV2) { $env:ODB_ESC_SEV2 } else { 'DBA-oncall (page, 30m)' } }
        'SEV3' { if ($env:ODB_ESC_SEV3) { $env:ODB_ESC_SEV3 } else { 'DBA-team queue (next business hour)' } }
        'SEV4' { if ($env:ODB_ESC_SEV4) { $env:ODB_ESC_SEV4 } else { 'backlog / problem record' } }
    }
}

if ($Help) {
    Write-Host "Usage: escalate_incident.ps1 -Incident <ID> -Severity <SEV1|SEV2|SEV3|SEV4> [--execute]"
    Write-Host "  SEV1 -> $(Get-EscTarget 'SEV1')"
    Write-Host "  SEV2 -> $(Get-EscTarget 'SEV2')"
    Write-Host "  SEV3 -> $(Get-EscTarget 'SEV3')"
    Write-Host "  SEV4 -> $(Get-EscTarget 'SEV4')"
    Write-Host "  No DB connection or credentials used."
    exit $script:EX_OK
}

if (-not $Incident -or -not $Severity) {
    Write-Error 'ERROR: -Incident and -Severity are required.'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Incident/-Severity'
    exit $script:EX_USAGE
}
if ($Incident -notmatch '^[A-Za-z0-9._-]{3,64}$') {
    Write-Error "ERROR: -Incident '$Incident' is not a valid ticket id."
    exit $script:EX_USAGE
}
$Severity = $Severity.ToUpperInvariant()
if ($Severity -notmatch '^SEV[1-4]$') {
    Write-Error 'ERROR: -Severity must be SEV1|SEV2|SEV3|SEV4.'
    exit $script:EX_USAGE
}
$target = Get-EscTarget $Severity

$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "escalate $Incident ($Severity) -> $target ; --dry-run default"

$today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
$ledgerDir = Split-Path -Parent $Ledger
if (-not (Test-Path $ledgerDir)) { New-Item -ItemType Directory -Force -Path $ledgerDir | Out-Null }

$escKey = "`t$Incident`t$today`tescalate`t$Severity`t"
if ((Test-Path -LiteralPath $Ledger) -and (Select-String -LiteralPath $Ledger -SimpleMatch $escKey -Quiet)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ incident = $Incident; severity = $Severity } -Msg 'already escalated to this tier today; no-op'
    exit $script:EX_OK
}

$ts   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$line = "$ts`t$Incident`t$today`tescalate`t$Severity`t$target"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would escalate and append to ledger ${Ledger}:")
    [Console]::Error.WriteLine("  $line")
    if ($Hook) { [Console]::Error.WriteLine("  would invoke ODB_ESCALATE_HOOK: $Hook $Incident $Severity `"$target`"") }
    [Console]::Error.WriteLine('(reversible: remove the line to retract; idempotent: re-escalate same tier today no-ops)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ incident = $Incident; severity = $Severity } -Msg 'dry-run preview; --execute to escalate'
    exit $script:EX_OK
}

Add-Content -LiteralPath $Ledger -Value $line -Encoding utf8

if ($Hook -and (Test-Path -LiteralPath $Hook)) {
    try { & $Hook $Incident $Severity $target 2>$null | Out-Null }
    catch {
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident } -Msg 'escalation hook threw (ledger note still recorded)'
    }
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'escalation recorded in ledger' -ScriptBlock {
    if (-not (Select-String -LiteralPath $Ledger -SimpleMatch $escKey -Quiet)) { throw 'escalation line not found' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident; severity = $Severity; target = $target } -Msg 'incident escalated per matrix'
exit $script:EX_OK
