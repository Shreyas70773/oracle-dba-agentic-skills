<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Incident triage + acknowledgment (L1). Behaviour-equivalent to incident_triage.sh.
  Runs the read-only triage snapshot through the SQLcl saved connection dba_ai_conn
  (wallet), classifies severity from the KEYVAL hints, and (on -Execute / --execute)
  writes a REVERSIBLE acknowledgment note to the local incident ledger.

  Triage itself is read-only; acknowledge records reversible state, so the script is
  T2 with a dry-run default. Runs on Oracle 19c and 23ai, EE (single_instance + Data
  Guard). Idempotent: acknowledging the same incident again today -> no-op.

.PARAMETER Incident
  Incident/ticket id to triage and acknowledge (e.g. INC0012345).
.PARAMETER Source
  Where the alert originated (alert|oem|monitoring|manual). Default manual.
.PARAMETER Execute
  Write the acknowledgment note. Without it: dry-run preview only (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Incident,
    [string]$Source = 'manual',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'incident-triage-ack'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'incident_triage.sql'
$Ledger  = if ($env:ODB_INCIDENT_LEDGER) { $env:ODB_INCIDENT_LEDGER } else { Join-Path (Join-Path $script:ODB_LOG_ROOT $Skill) 'incident_ledger.tsv' }

if ($Help) {
    Write-Host "Usage: incident_triage.ps1 -Incident <ID> [-Source <s>] [--execute]"
    Write-Host "  Triage report is read-only and always runs. Acknowledge is T2 (reversible)."
    Write-Host "  Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

# Honour both -Execute (PS-native) and a bare --execute token (behaviour parity with .sh).
$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)

if (-not $Incident) {
    Write-Error 'ERROR: -Incident <ID> is required.'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing -Incident'
    exit $script:EX_USAGE
}
if ($Incident -notmatch '^[A-Za-z0-9._-]{3,64}$') {
    Write-Error "ERROR: -Incident '$Incident' is not a valid ticket id."
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid incident id'
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'triage report (read) + acknowledge (T2, reversible) ; --dry-run default'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok -Extra @{ incident = $Incident } -Msg 'collecting triage snapshot (read-only)'
$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE; if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $rc; incident = $Incident } -Msg 'triage query failed'
    exit $rc
}
Write-Output $reportText

$severity = 'SEV3'
$m = [regex]::Matches($reportText, 'KEYVAL severity_hint=([^\s]+)')
if ($m.Count -gt 0) { $severity = $m[$m.Count - 1].Groups[1].Value }
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Key 'triage_severity' -Value $severity
[Console]::Error.WriteLine("----- triage severity hint for ${Incident}: $severity -----")

$today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
$ledgerDir = Split-Path -Parent $Ledger
if (-not (Test-Path $ledgerDir)) { New-Item -ItemType Directory -Force -Path $ledgerDir | Out-Null }

$ackPattern = "`t$Incident`t$today`tack`t"
if ((Test-Path -LiteralPath $Ledger) -and (Select-String -LiteralPath $Ledger -SimpleMatch $ackPattern -Quiet)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ incident = $Incident; severity = $severity } -Msg 'already acknowledged today; no-op'
    exit $script:EX_OK
}

$ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$line = "$ts`t$Incident`t$today`tack`t$severity`t$Source"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would append ack to ledger ${Ledger}:")
    [Console]::Error.WriteLine("  $line")
    [Console]::Error.WriteLine('(reversible: remove the line to un-acknowledge; idempotent: re-running today no-ops)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ incident = $Incident; severity = $severity } -Msg 'dry-run preview; --execute to acknowledge'
    exit $script:EX_OK
}

Add-Content -LiteralPath $Ledger -Value $line -Encoding utf8

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ack recorded in ledger' -ScriptBlock {
    if (-not (Select-String -LiteralPath $Ledger -SimpleMatch $ackPattern -Quiet)) { throw 'ack line not found' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident; severity = $severity; source = $Source } -Msg 'incident acknowledged'
exit $script:EX_OK
