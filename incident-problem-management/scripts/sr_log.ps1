<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Oracle Service Request (SR) logging (L2). Behaviour-equivalent to sr_log.sh.
  Assembles a complete SR package locally - a structured SR draft (problem statement,
  severity, configuration facts pulled read-only from dba_ai_conn) plus the diagnostic
  bundle reference - and records it in the SR register. It does NOT auto-submit to My
  Oracle Support: MOS submission needs CSI/SSO credentials and is environment-specific,
  so the upload is left to a site hook (ODB_SR_HOOK) or a human; this script PREPARES
  + REGISTERS only.

  T2 (reversible): writing an SR draft / register entry is reversible. Dry-run default
  so the package is reviewed first. Idempotent: an SR draft already prepared for this
  incident today -> no-op. Config facts read-only via dba_ai_conn (wallet). 19c/23ai.

.PARAMETER Incident
  Internal incident/ticket id (e.g. INC0012345).
.PARAMETER Severity
  Oracle MOS SR severity (1 = production down .. 4 = minor).
.PARAMETER Summary
  One-line problem summary for the SR title.
.PARAMETER Diag
  Path to the AHF/TFA collection zip to reference.
.PARAMETER Execute
  Prepare draft + register SR (+ run ODB_SR_HOOK). Without it: dry-run (DEFAULT).
#>
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
[CmdletBinding()]
param(
    [string]$Incident,
    [string]$Severity,
    [string]$Summary,
    [string]$Diag,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'incident'
$Task  = 'sr-log'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$SrDir     = if ($env:ODB_SR_DIR) { $env:ODB_SR_DIR } else { Join-Path (Join-Path $script:ODB_LOG_ROOT $Skill) 'sr' }
$Register  = Join-Path $SrDir 'sr_register.tsv'
$ConfigSql = Join-Path (Resolve-Path "$PSScriptRoot/../sql").Path 'sr_config_facts.sql'
$Hook      = $env:ODB_SR_HOOK

if ($Help) {
    Write-Host 'Usage: sr_log.ps1 -Incident <ID> -Severity <1-4> -Summary "<text>" [-Diag <zip>] [--execute]'
    Write-Host '  Pulls config facts read-only via dba_ai_conn. Never submits to MOS without a site hook.'
    Write-Host '  No credentials on argv; MOS CSI/SSO live in the wallet / the hook, never here.'
    exit $script:EX_OK
}

if (-not $Incident -or -not $Severity -or -not $Summary) {
    Write-Error 'ERROR: -Incident, -Severity and -Summary are required.'
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if ($Incident -notmatch '^[A-Za-z0-9._-]{3,64}$') { Write-Error "ERROR: -Incident '$Incident' is not a valid ticket id."; exit $script:EX_USAGE }
if ($Severity -notmatch '^[1-4]$') { Write-Error 'ERROR: -Severity must be 1-4 (MOS scale).'; exit $script:EX_USAGE }
$Summary = ($Summary -replace "[`t`r`n]", '')

$argv = @($args) + @(if ($Execute) { '--execute' }) + @(if ($DryRun) { '--dry-run' })
[void](Require-DryRun -Argv $argv)
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "prepare + register SR for $Incident (MOS sev $Severity) ; --dry-run default"

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$configFacts = '(config facts unavailable)'
if (Test-Path -LiteralPath $ConfigSql) {
    $cf = Connect-Db -Skill $Skill -Task $Task -Sql "@$ConfigSql"
    if ($LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE) { $configFacts = ($cf | Out-String).Trim() }
    else { $configFacts = "(config facts query failed rc=$LASTEXITCODE)" }
}

if (-not (Test-Path $SrDir)) { New-Item -ItemType Directory -Force -Path $SrDir | Out-Null }
$today  = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
$draft  = Join-Path $SrDir "sr_${Incident}_${today}.md"
$regKey = "`t$Incident`t$today`tsr_prepared`t"

if ((Test-Path -LiteralPath $draft) -and (Test-Path -LiteralPath $Register) -and (Select-String -LiteralPath $Register -SimpleMatch $regKey -Quiet)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Extra @{ incident = $Incident; draft = $draft } -Msg 'SR already prepared today; no-op'
    exit $script:EX_OK
}

$diagLabel = if ($Diag) { $Diag } else { '<attach AHF/TFA zip from scripts/collect_diagnostics.ps1>' }
$ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$draftBody = @"
# Oracle Service Request draft - $Incident
- Prepared (UTC): $ts
- Internal incident: $Incident
- Requested MOS severity: $Severity
- Summary: $Summary
- Diagnostic bundle: $diagLabel

## Configuration facts (read-only, from dba_ai_conn)
``````
$configFacts
``````

## Problem description (fill in before submitting)
- What happened / first occurrence / frequency:
- Business impact:
- Recent changes (patches, config, load):
- Steps already taken:

## Attachments checklist
- [ ] AHF/TFA diagcollect zip ($diagLabel)
- [ ] Relevant alert.log excerpt + incident trace(s) from ADR
- [ ] For ORA-00600/07445: the full first-occurrence trace and incident package
"@

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would write SR draft: $draft")
    [Console]::Error.WriteLine("----- [dry-run] would append to register: $Register")
    [Console]::Error.WriteLine('----- draft preview: -----')
    [Console]::Error.WriteLine($draftBody)
    if ($Hook) { [Console]::Error.WriteLine("----- would invoke ODB_SR_HOOK: $Hook $draft $Severity") }
    [Console]::Error.WriteLine('(reversible: delete the draft + register line; idempotent: re-running today no-ops)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ incident = $Incident } -Msg 'dry-run preview; --execute to prepare+register SR'
    exit $script:EX_OK
}

Set-Content -LiteralPath $draft -Value $draftBody -Encoding utf8
$regLine = "$ts`t$Incident`t$today`tsr_prepared`t$Severity`t$draft"
Add-Content -LiteralPath $Register -Value $regLine -Encoding utf8

if ($Hook -and (Test-Path -LiteralPath $Hook)) {
    try { & $Hook $draft $Severity 2>$null | Out-Null }
    catch { Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident } -Msg 'SR hook threw (draft still prepared)' }
}

$post = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'SR draft + register entry present' -ScriptBlock {
    if (-not (Test-Path -LiteralPath $draft)) { throw 'draft missing' }
    if (-not (Select-String -LiteralPath $Register -SimpleMatch $regKey -Quiet)) { throw 'register entry missing' }
}
if ($post -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ incident = $Incident; mos_severity = $Severity; draft = $draft } -Msg 'SR package prepared and registered'
[Console]::Error.WriteLine("SR draft ready for review/submission: $draft")
exit $script:EX_OK
